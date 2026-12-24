import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastReliabilityTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        try await super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "podcast-reliability-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("podcast-reliability-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makePlayer() throws -> AudioPlayerService {
        let directory = makeDirectory()
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: nil,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Podcast reliability tests must not activate audio") }
        )
        let modes = ListeningPlayModeStore.shared.ledger
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.currentSong = nil
            player.stop()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        return player
    }

    // MARK: - Intro / Outro

    func testLocalPodcastUsesSpokenWordIntroOutroAndRSSEpisodeDoesNot() throws {
        let player = try makePlayer()
        let localPodcast = Song(
            id: "local-podcast-\(UUID().uuidString)",
            title: "Episode 1",
            albumTitle: "Local Show \(UUID().uuidString)",
            artistName: "Creator",
            albumArtistName: "Creator",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/Podcasts/LocalShow/01.mp3",
            sourceID: "local-source",
            genre: "Podcast"
        )
        let bookID = player.spokenWordBookID(for: localPodcast)
        let expected = SpokenWordIntroOutro(introSeconds: 180, outroSeconds: 60)
        cleanups.append { SpokenWordIntroOutroPreferences.shared.set(nil, forBookID: bookID) }
        SpokenWordIntroOutroPreferences.shared.set(expected, forBookID: bookID)

        XCTAssertEqual(player.spokenWordIntroOutro(for: localPodcast), expected)

        let rssEpisode = Song(
            id: "podcast:\(UUID().uuidString)",
            title: "RSS Episode",
            albumTitle: "RSS Show",
            artistName: "Host",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "https://media.example.com/ep.mp3",
            sourceID: PodcastPlaybackSong.sourceID,
            genre: PodcastPlaybackSong.genre
        )
        XCTAssertNil(player.spokenWordIntroOutro(for: rssEpisode))
    }

    func testOutroSkipClearsHandledStateWhenUserSeeksBackBeforeOutro() throws {
        let player = try makePlayer()
        let song = Song(
            id: "outro-reset-\(UUID().uuidString)",
            title: "Chapter 1",
            albumTitle: "Book",
            artistName: "Author",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/tmp/chapter1.mp3",
            sourceID: "local-source",
            genre: "Audiobook"
        )
        cleanups.append {
            PodcastPlaybackState.shared.outroHandledEpisodeID = nil
            PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = nil
        }

        player.currentSong = song
        player.isPlaying = true
        player.duration = 1800
        player.currentTime = 1200
        PodcastPlaybackState.shared.outroHandledEpisodeID = song.id
        PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = song.id

        var finishedCount = 0
        player.applyOutroSkipIfNeeded(
            for: song,
            skip: SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 60),
            totalDuration: 1800,
            trigger: "spoken-word-outro"
        ) {
            finishedCount += 1
        }
        XCTAssertEqual(finishedCount, 0)
        XCTAssertNil(PodcastPlaybackState.shared.outroHandledEpisodeID)
        XCTAssertNil(PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID)
    }

    // MARK: - Podcast & Spoken-Word KVS Catch-up

    func testPodcastStoreApplyBumpsDefinitionModifiedAtOnFeedMove() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let oldURL = URL(string: "https://old.example.com/rss.xml")!
        let newURL = URL(string: "https://new.example.com/rss.xml")!
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let initialFeed = PodcastFeed(title: "Moved Show", items: [
            PodcastFeedItem(guid: "ep1", title: "Ep 1", publishedAt: t0, enclosureURL: URL(string: "https://media.example.com/1.mp3"))
        ])
        let subscribed = PodcastFeedMerge.subscribe(feed: initialFeed, feedURL: oldURL, directoryID: 99, now: t0)
        let check = PodcastRegionGate.Check(country: PodcastAvailabilityService.shared.policy.directoryCountry,
                                            available: true, checkedAt: Date())
        defaults.set(try JSONEncoder().encode([subscribed.show.id: check]), forKey: "primuse.podcast.regionChecks.v1")
        struct SeedLibrary: Encodable { var shows: [PodcastShow]; var removed: [String: Date] }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(SeedLibrary(shows: [subscribed.show], removed: [:]))
        try data.write(to: directory.appendingPathComponent("shows.json"))

        let store = PodcastStore(defaults: defaults, directory: directory)
        store.loadIfNeeded()
        for _ in 0..<50 where !store.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.subscribedShows.first?.definitionModifiedAt, t0)

        var movedFeed = initialFeed
        movedFeed.newFeedURL = newURL
        let mergedMove = PodcastFeedMerge.refresh(
            show: subscribed.show,
            existing: subscribed.episodes,
            feed: movedFeed,
            now: t0.addingTimeInterval(60)
        )
        store.apply(mergedMove, etag: "\"v2\"", lastModified: nil, upgradedURL: newURL)

        let updated = try XCTUnwrap(store.subscribedShows.first)
        XCTAssertEqual(updated.feedURL, newURL)
        XCTAssertEqual(updated.id, subscribed.show.id)
        XCTAssertGreaterThan(updated.definitionModifiedAt, t0)
        let first = try XCTUnwrap(mergedMove.episodes.first)
        XCTAssertEqual(store.episode(id: first.id)?.episode.title, first.title)
        movedFeed.items.insert(PodcastFeedItem(guid: "ep2", title: "Ep 2", publishedAt: t0.addingTimeInterval(120),
            enclosureURL: URL(string: "https://media.example.com/2.mp3")), at: 0)
        let second = PodcastFeedMerge.refresh(show: updated, existing: mergedMove.episodes,
                                              feed: movedFeed, now: t0.addingTimeInterval(180))
        store.apply(second, etag: nil, lastModified: nil, upgradedURL: newURL)
        XCTAssertEqual(second.episodes.count, 2)
        for episode in second.episodes { XCTAssertEqual(store.episode(id: episode.id)?.episode, episode) }
        for _ in 0..<10 {
            store.setLiked(true, episode: first)
            store.setLiked(false, episode: first)
        }
        let newest = try XCTUnwrap(second.episodes.first { $0.id != first.id })
        store.setLiked(true, episode: newest)
        store.flush()
        await store.persistenceTask?.value
        let reloaded = PodcastStore(defaults: defaults, directory: directory)
        reloaded.loadIfNeeded()
        for _ in 0..<100 where !reloaded.isLoaded { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(reloaded.likedEpisodeIDs, [newest.id])
        XCTAssertEqual(reloaded.likedEpisodes().first?.episode.title, newest.title)
    }

    func testCloudKVSMergingRegistrationPullsRemoteChangesEvenWhenLocalRevisionIsNewer() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)
        let key = "primuse_podcast_merging_test_\(UUID().uuidString)"
        let remoteStore = InMemoryCloudKVSStore()
        let sync = CloudKVSSync(store: remoteStore, defaults: defaults, observing: nil)

        var reloadCount = 0
        sync.registerMerging(key: key) { reloadCount += 1 }
        defaults.set(false, forKey: CloudSyncChannel.settings.defaultsKey)
        defaults.set("local-copy", forKey: key)
        sync.markChanged(key: key)

        remoteStore.set("remote-copy", forKey: key)
        remoteStore.set(10.0, forKey: "\(key)__updatedAt")
        remoteStore.set("other-device", forKey: "\(key)__writerID")
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)

        let result = sync.catchUp()
        XCTAssertEqual(result.pulled, 1)
        XCTAssertEqual(result.pushed, 0)
        XCTAssertGreaterThanOrEqual(reloadCount, 1)
        XCTAssertEqual(defaults.string(forKey: key), "remote-copy")
    }

    func testBulkDownloadRemovalKeepsPlayingAndOtherShowsAndPersistsOnlyFinalState() async throws {
        let root = makeDirectory()
        var seed: [String: PodcastDownloadStore.Record] = [:]
        for index in 0..<202 {
            let id = String(index)
            let file = id + ".mp3"
            try Data([7]).write(to: root.appendingPathComponent(file))
            seed[id] = .init(episodeID: id, showID: index == 201 ? "keep" : "remove",
                             fileName: file, bytes: 1, downloadedAt: Date(), automatic: index == 1 || index == 201)
        }
        let index = root.appendingPathComponent("index.json")
        try JSONEncoder().encode(seed).write(to: index)
        let store = PodcastDownloadStore(directory: root)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .primusePodcastDownloadsDidChange, object: nil, queue: .main
        ) { note in
            if note.object as? PodcastDownloadStore === store { changes.withLock { $0 += 1 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertEqual(store.downloadIDsByShow(), ["keep": ["201"], "remove": ["1"]])
        XCTAssertEqual(store.downloadIDsByShow(includesManual: true)["remove"]?.count, 201)
        store.deleteAll(showID: "remove", keeping: ["0"])
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(Set(store.records.keys), ["0", "201"])
        store.deleteEpisodes(["201"])
        store.deleteAll(showID: "remove", keeping: ["0"])
        XCTAssertEqual(changes.withLock { $0 }, 2)
        await store.finishPendingWrites()
        let saved = try JSONDecoder().decode([String: PodcastDownloadStore.Record].self, from: Data(contentsOf: index))
        XCTAssertEqual(saved, store.records)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["0.mp3", "index.json"])
        XCTAssertEqual(PodcastDownloadStore(directory: root).records, saved)
    }

    func testBookAndLocalPodcastMarksSurviveCloudRoundTripAndClearOnce() async throws {
        let url = makeDirectory().appendingPathComponent("progress.json")
        let store = SpokenWordStore(storeURL: url)
        let ids = (0..<5_200).map { "chapter-\($0)" }
        store.markFinished(true, songIDs: ["other"])
        store.markFinished(true, songIDs: ids)
        XCTAssertEqual(store.finishedAt.count, ids.count + 1)
        let merged = await store.mergeBeforeBackgroundUpload(read: { nil }, publish: {
            XCTAssertLessThanOrEqual($0.count, SpokenWordSyncPolicy.uploadByteBudget)
        })
        XCTAssertTrue(merged)
        store.persistLocally()
        let reloaded = SpokenWordStore(storeURL: url)
        XCTAssertTrue(ids.allSatisfy { reloaded.isFinished(songID: $0) })
        for id in ids.prefix(1000) { reloaded.rememberPosition(150, duration: 600, forSongID: id) }
        let before = reloaded.revision
        reloaded.clearProgress(songIDs: ids)
        reloaded.clearProgress(songIDs: ids)
        XCTAssertEqual(reloaded.revision, before + 1)
        XCTAssertTrue(reloaded.positions.isEmpty)
        XCTAssertEqual(Set(reloaded.finishedAt.keys), ["other"])
        reloaded.persistLocally()
        let cleared = SpokenWordStore(storeURL: url)
        XCTAssertFalse(cleared.adoptServerProgress(songID: ids[0], position: 500, duration: 600,
                                                   isFinished: false, updatedAt: .distantPast))
        XCTAssertEqual(Set(cleared.finishedAt.keys), ["other"])
    }

    // MARK: - Audiobookshelf Progress Sync

    func testAudiobookshelfRoutedProgressBatchesFiftyBooksAndRetriesOnlyMissingOrChangedItems() async throws {
        actor Server {
            var batches: [[String]] = []
            var details: [String] = []
            var reads = 0

            func respond(to request: URLRequest) throws -> (Data, URLResponse) {
                let url = try XCTUnwrap(request.url)
                let payload: Any
                var status = 200
                func book(_ id: String) -> [String: Any] {
                    let file: [String: Any] = ["ino": id, "duration": 90, "metadata": ["ext": ".mp3"]]
                    return ["id": id, "libraryId": id == "b48" ? "hidden" : "books", "mediaType": "book",
                            "media": ["audioFiles": [file]]]
                }
                switch url.path {
                case "/api/libraries":
                    payload = ["libraries": [["id": "books", "mediaType": "book", "name": "Books"]]]
                case "/api/me":
                    reads += 1
                    let rows = (0..<51).map { i -> [String: Any] in
                        ["libraryItemId": "b\(i)", "currentTime": reads >= 3 && i == 2 ? 37 : 12,
                         "duration": 90, "lastUpdate": 1_700_000_000_000 - i * 1000]
                    }
                    payload = ["mediaProgress": rows]
                case "/api/items/batch/get":
                    let data = try XCTUnwrap(request.httpBody)
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String]])
                    let ids = try XCTUnwrap(json["libraryItemIds"])
                    batches.append(ids)
                    payload = ["libraryItems": ids.reversed().filter { reads > 1 || $0 != "b49" }.map(book)]
                default:
                    details.append(url.lastPathComponent)
                    status = reads == 1 ? 500 : 200
                    payload = book(url.lastPathComponent)
                }
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                return (try JSONSerialization.data(withJSONObject: payload), response)
            }
        }

        let server = Server()
        let source = MusicSource(id: UUID().uuidString, name: "Books", type: .audiobookshelf, host: "books.invalid")
        let connector = AudiobookshelfSource(
            sourceID: source.id, host: "books.invalid", port: nil, useSSL: true, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey, excludedLibraryIDs: ["hidden"],
            transport: AudiobookshelfRequestTransport(data: { try await server.respond(to: $0) },
                                                       download: { _ in throw URLError(.unsupportedURL) })
        )
        let router = SourceConnectionRouter(sourceID: source.id, candidates: [
            .init(kind: .localAddress, endpoint: nil, connector: connector),
            .init(kind: .publicAddress, endpoint: nil, connector: connector)
        ], runtime: SourceConnectionRuntime(), endpointProbe: { _ in }) { _ in }
        let provider = RoutedAudiobookshelfConnector(
            sourceID: source.id, routing: router, routedSupportsSidecarWriting: false, routedPreferredDeleteBatchSize: 1
        )
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in provider })
        let first = try await manager.fetchRecentAudiobookshelfProgress(for: source)
        XCTAssertEqual(first.count, 48)
        XCTAssertTrue(first.first?.songPath.contains("/b0/") == true)
        let next = try await manager.fetchRecentAudiobookshelfProgress(for: source)
        XCTAssertEqual(next.count, 49)
        XCTAssertTrue(next.last?.songPath.contains("/b49/") == true)
        let changed = try await manager.fetchRecentAudiobookshelfProgress(for: source)
        guard changed.count == 49 else { return XCTFail("Missing progress after a partial retry") }
        XCTAssertEqual(changed[2].position, 37)
        let again = try await manager.fetchRecentAudiobookshelfProgress(for: source)
        XCTAssertEqual(again, changed)
        let filtered = try await connector.fetchServerListeningProgress(for: [changed[0].songPath, changed[2].songPath])
        XCTAssertEqual(filtered, [changed[0], changed[2]])
        let batches = await server.batches
        XCTAssertEqual(batches.first?.count, 50)
        XCTAssertEqual(Array(batches.dropFirst()), [["b49"], ["b2"]])
        let details = await server.details
        XCTAssertEqual(details, ["b49", "b49"])
        let reads = await server.reads
        XCTAssertEqual(reads, 5)
    }

    func testAudiobookshelfBoundaryAndShortPositionsReplaceOnlyOlderProgress() async throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("spoken.json"))
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: "one", kind: .file(ino: "two"), fileExtension: "mp3")
        let song = Song(id: "c", title: "Second", duration: 60, fileFormat: .mp3, filePath: path, sourceID: "abs")
        let stamp = Date().addingTimeInterval(-600)
        func merge(_ seconds: Double, offset: Double, finished: Bool = false) async -> Int? {
            let record = ServerListeningProgress(songPath: path, position: seconds, duration: 60, isFinished: finished,
                                                 updatedAt: stamp.addingTimeInterval(offset))
            return await store.adoptListeningProgress([record], songIDsByPath: [path: song.id], isCurrent: { true })
        }
        _ = await merge(60, offset: 1, finished: true)
        XCTAssertTrue(store.isFinished(songID: song.id))
        for (index, value) in [0.0, 15, 53].enumerated() {
            let count = await merge(value, offset: Double(index + 2))
            XCTAssertEqual(count, 1)
            XCTAssertFalse(store.isFinished(songID: song.id))
            XCTAssertEqual(store.resumePosition(for: song, rewind: .unchanged), value)
            let duplicate = await merge(value, offset: Double(index + 2))
            XCTAssertEqual(duplicate, 0)
        }
        store.rememberPosition(7, duration: 18, forSongID: song.id, precise: true)
        XCTAssertFalse(store.isFinished(songID: song.id))
        let late = await merge(0, offset: 10)
        XCTAssertEqual(late, 0)
        XCTAssertEqual(store.resumePosition(for: song, rewind: .unchanged), 7)
    }

    func testShortAudiobookshelfChapterFinishesBeforeFirstAutosaveEvenWhenSleepStopsPlayback() async throws {
        let player = try makePlayer()
        let id = UUID().uuidString
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: id, kind: .file(ino: "1"), fileExtension: "mp3")
        let chapter = Song(id: id, title: "Chapter", duration: 12, fileFormat: .mp3, filePath: path,
                           sourceID: "abs", genre: "Audiobook")
        let store = SpokenWordStore.shared
        cleanups.append { store.clearProgress(songIDs: [id]) }
        player.setQueue([chapter], startAt: 0)
        player.currentSong = chapter
        player.pendingSpokenWordResumeSongID = nil
        player.playID = UUID()
        player.registerPlayIntent()
        let ticket = player.beginAutomaticAdvanceTransport(itemID: id, reason: "short-chapter")
        player.duration = chapter.duration
        player.currentTime = 7
        player.isPlaying = true
        player.rememberSpokenWordPosition(force: true)
        XCTAssertEqual(store.position(forSongID: id)?.position, 7)
        XCTAssertFalse(store.isFinished(songID: id))
        player.currentTime = 11.95
        player.sleepStopAfterSongID = id
        await player.handleTrackEnd(advanceTicket: ticket, trigger: "decoder-ended", transportIsActive: true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(store.isFinished(songID: id))
        XCTAssertNil(store.position(forSongID: id))
        XCTAssertNotEqual(PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID, id)
    }

    func testScanProgressBatchesFinishedChaptersAndPreservesEveryMark() async throws {
        let url = makeDirectory().appendingPathComponent("spoken.json")
        let store = SpokenWordStore(storeURL: url)
        store.rememberPosition(275, duration: 600, forSongID: "local")
        let local = try XCTUnwrap(store.position(forSongID: "local"))
        let stamp = local.updatedAt.addingTimeInterval(-10_000)
        let count = 5_200
        var ids = ["local": "local", "next": "next"]
        var records: [ServerListeningProgress] = []
        for i in 0..<count {
            let path = "track-\(i)"
            ids[path] = "chapter-\(i)"
            // 一本书里各文件共享更新时间，保留上限会落在同一本书内。
            records.append(.init(songPath: path, position: 600, duration: 600, isFinished: true,
                                 updatedAt: stamp.addingTimeInterval(Double(i / 175))))
        }
        records.append(.init(songPath: "missing", position: 600, duration: 600, isFinished: true, updatedAt: stamp))
        records.append(.init(songPath: "local", position: 600, duration: 600, isFinished: true, updatedAt: stamp))
        records.append(.init(songPath: "next", position: 150, duration: 600, isFinished: false, updatedAt: stamp))
        let before = store.revision
        let start = ContinuousClock.now
        let adopted = await store.adoptListeningProgress(records, songIDsByPath: ids, isCurrent: { true })
        let changes = store.revision - before
        print("ABS progress records=\(count) changes=\(changes) elapsed=\(ContinuousClock.now - start)")
        XCTAssertGreaterThan(try XCTUnwrap(adopted), 0)
        XCTAssertLessThan(changes, 100)
        XCTAssertEqual(store.finishedAt.count, count)
        XCTAssertNotNil(store.finishedAt["chapter-0"])
        XCTAssertNotNil(store.finishedAt["chapter-5199"])
        XCTAssertEqual(store.position(forSongID: "local"), local)
        XCTAssertNil(store.remoteListeningChange(forSongID: "local"))
        XCTAssertEqual(store.position(forSongID: "next")?.position, 150)
        let retained = store.finishedAt
        let repeated = await store.adoptListeningProgress(Array(records.reversed()), songIDsByPath: ids, isCurrent: { true })
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(store.revision, before + changes)
        XCTAssertEqual(store.finishedAt, retained)
        store.persistLocally()
        let reloaded = SpokenWordStore(storeURL: url)
        XCTAssertEqual(reloaded.finishedAt, retained)
        XCTAssertEqual(reloaded.remoteListeningChange(forSongID: "next"), stamp)
    }

    func testBookProgressExcludesPlayingChapterAndStopsWhenRequestChanges() async {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("spoken.json"))
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)
        let records = (0..<500).map {
            ServerListeningProgress(songPath: "file-\($0)", position: 75, duration: 600, isFinished: false, updatedAt: stamp)
        }
        let ids = Dictionary(uniqueKeysWithValues: records.map { ($0.songPath, $0.songPath) })
        let result = await store.adoptListeningProgress(
            records, songIDsByPath: ids, excludingPath: "file-1", protectedAtStart: "file-2",
            protectedSongID: { "file-3" }, isCurrent: { store.revision == 0 }
        )
        XCTAssertNil(result)
        XCTAssertEqual(store.revision, 1)
        XCTAssertEqual(store.position(forSongID: "file-0")?.position, 75)
        XCTAssertNil(store.position(forSongID: "file-1"))
        XCTAssertNil(store.position(forSongID: "file-2"))
        XCTAssertNil(store.position(forSongID: "file-3"))
        XCTAssertNil(store.position(forSongID: "file-499"))
    }

    func testAudiobookshelfRefreshChecksSourceBetweenBatchesAndNotifiesOnlyForAdoptedChapters() async throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("spoken.json"))
        let source = MusicSource(id: "abs-sync", name: "ABS", type: .audiobookshelf)
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)
        let records = (0..<512).map { i in
            ServerListeningProgress(songPath: AudiobookshelfAPIProtocol.trackPath(
                itemID: "book", kind: .file(ino: String(i)), fileExtension: "mp3"
            ), position: 600, duration: 600, isFinished: true, updatedAt: stamp)
        }
        let songs = try records.map { record in
            Song(id: try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: source.id, trackPath: record.songPath)),
                 title: "Chapter", duration: 600, fileFormat: .mp3, filePath: record.songPath, sourceID: source.id)
        }
        var sources = [source]
        var adopted: [String] = []
        var finishes = 0
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { sources },
            songs: { _, _ in songs }, fetch: { _ in [] }, fetchAudiobookshelf: { _ in records },
            protectedSongID: { songs[1].id }, didAdopt: { song in
                adopted.append(song.id)
                if adopted.count == 1 { sources = [] }
            }, didFinishAdopting: { finishes += 1 }
        )
        await sync.refresh()
        XCTAssertEqual(store.revision, 1)
        XCTAssertFalse(store.isFinished(songID: songs[1].id))
        XCTAssertFalse(store.isFinished(songID: songs[511].id))
        XCTAssertEqual(finishes, 0)
        sources = [source]
        await sync.refresh(manual: true)
        XCTAssertEqual(adopted, songs.map(\.id).filter { $0 != songs[1].id })
        XCTAssertEqual(finishes, 1)
        XCTAssertLessThan(store.revision, 10)
    }

    func testServerProgressSyncCoordinatorAdoptsAudiobookshelfProgressByBoundedIDsAndProtectsPlayingItem() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        var absSource = MusicSource(
            id: "abs-src-\(UUID().uuidString)",
            name: "My ABS",
            type: .audiobookshelf,
            host: "abs.example.com"
        )
        absSource.excludedServerLibraryIDs = ["excluded-lib"]

        let path1 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4b")
        let path2 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_2", kind: .file(ino: "2"), fileExtension: "m4b")
        let pathExcluded = AudiobookshelfAPIProtocol.trackPath(itemID: "li_3", kind: .episode(id: "ep_3"), fileExtension: "mp3")
        let id1 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path1))
        let id2 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path2))
        let idExcluded = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: pathExcluded))

        // 文件类型提示发生变化时，服务端条目和 inode 仍然指向同一章。
        let oldPath = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4a")
        let song1 = Song(id: id1, title: "Book 1", duration: 3600, fileFormat: .m4a, filePath: oldPath, sourceID: absSource.id, genre: "Audiobook", serverLibraryID: "lib-main")
        let song2 = Song(id: id2, title: "Book 2", duration: 3600, fileFormat: .m4a, filePath: path2, sourceID: absSource.id, genre: "Audiobook", serverLibraryID: "lib-main")
        let songExcluded = Song(id: idExcluded, title: "Hidden Ep", duration: 1800, fileFormat: .mp3, filePath: pathExcluded, sourceID: absSource.id, genre: "Podcast", serverLibraryID: "excluded-lib")

        let allSongsByID = [id1: song1, id2: song2, idExcluded: songExcluded]
        var requestedIDBatches: [[String]] = []
        var adoptedIDs: [String] = []
        var finishCount = 0
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)

        let coordinator = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults,
            store: store,
            sources: { [absSource] },
            songs: { sourceID, ids in
                XCTAssertEqual(sourceID, absSource.id)
                requestedIDBatches.append(ids)
                return ids.compactMap { allSongsByID[$0] }
            },
            fetch: { _ in [] },
            fetchAudiobookshelf: { _ in
                [
                    ServerListeningProgress(songPath: path1, position: 420, duration: 3600, isFinished: false, updatedAt: stamp),
                    ServerListeningProgress(songPath: path2, position: 900, duration: 3600, isFinished: false, updatedAt: stamp),
                    ServerListeningProgress(songPath: pathExcluded, position: 300, duration: 1800, isFinished: false, updatedAt: stamp),
                ]
            },
            protectedSongID: { song2.id },
            didAdopt: { adoptedIDs.append($0.id) },
            didFinishAdopting: { finishCount += 1 }
        )

        XCTAssertTrue(coordinator.hasSources)
        await coordinator.refresh(manual: true)

        XCTAssertEqual(requestedIDBatches, [[id1, id2, idExcluded]])
        XCTAssertEqual(adoptedIDs, [song1.id])
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(store.position(forSongID: song1.id)?.position ?? -1, 420, accuracy: 0.5)
        XCTAssertNil(store.position(forSongID: song2.id))
        XCTAssertNil(store.position(forSongID: songExcluded.id))
    }

    func testAudiobookshelfUsesStoredTVIDAndProtectsThePlayingChapter() async throws {
        let abs = MusicSource(id: "books", name: "Books", type: .audiobookshelf)
        let path = AudiobookshelfAPIProtocol.trackPath(itemID: "item", kind: .file(ino: "11"), fileExtension: "mp3")
        let longID = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: abs.id, trackPath: path))
        let id = TVScanPipelinePolicy.canonicalSongID(longID)
        let song = Song(id: id, title: "Chapter", fileFormat: .mp3, filePath: path, sourceID: abs.id)
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("spoken.json"))
        var playing: String? = id
        var adopted = [String]()
        let sync = ServerSpokenWordProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [abs] },
            songs: { _, ids in ids == [longID] ? [song] : [] }, fetch: { _ in [] },
            fetchAudiobookshelf: { _ in
                [ServerListeningProgress(songPath: path, position: 120, duration: 900, isFinished: false, updatedAt: Date())]
            }, protectedSongID: { playing }, didAdopt: { adopted.append($0.id) }
        )
        await sync.refresh(manual: true)
        XCTAssertNil(store.position(forSongID: id))
        playing = nil
        await sync.refresh(manual: true)
        XCTAssertEqual(adopted, [id])
        XCTAssertEqual(store.position(forSongID: id)?.position, 120)
        XCTAssertNil(store.position(forSongID: longID))
    }

    func testAudiobookshelfSyncRecordsFailureAndSkipsCooldownWhenLibraryUnavailable() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        let absSource = MusicSource(
            id: "abs-err-\(UUID().uuidString)",
            name: "ABS Error",
            type: .audiobookshelf,
            host: "abs.example.com"
        )
        let path1 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4b")
        let id1 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path1))
        let song1 = Song(id: id1, title: "Book 1", duration: 3600, fileFormat: .m4a, filePath: path1, sourceID: absSource.id, genre: "Audiobook")

        @MainActor final class SyncState {
            var libraryReady = false
            var shouldThrow = false
        }
        let state = SyncState()
        var fetchCount = 0
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)

        let coordinator = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults,
            store: store,
            sources: { [absSource] },
            songs: { _, ids in state.libraryReady ? [song1].filter { ids.contains($0.id) } : nil },
            fetch: { _ in [] },
            fetchAudiobookshelf: { _ in
                fetchCount += 1
                if state.shouldThrow { throw URLError(.cannotConnectToHost) }
                return [ServerListeningProgress(songPath: path1, position: 500, duration: 3600, isFinished: false, updatedAt: stamp)]
            },
            protectedSongID: { nil }
        )

        await coordinator.refresh()
        XCTAssertEqual(fetchCount, 1)
        XCTAssertNil(store.position(forSongID: song1.id))

        state.libraryReady = true
        await coordinator.refresh()
        XCTAssertEqual(fetchCount, 2, "Unanswered library round must not start cooldown")
        XCTAssertEqual(store.position(forSongID: song1.id)?.position ?? -1, 500, accuracy: 0.5)

        state.shouldThrow = true
        await coordinator.refresh(manual: true)
        XCTAssertTrue(coordinator.failedSourceIDs.contains(absSource.id))
    }

    // MARK: - Sleep Timer (Shake-to-Extend Default OFF + Wake-Up Smart Rewind)

    func testSleepTimerShakeToExtendDefaultsOffAndRespectsWindowAndCooldown() throws {
        let player = try makePlayer()
        let prevExists = UserDefaults.standard.object(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        cleanups.append {
            player.cancelSleep()
            if let prevExists {
                UserDefaults.standard.set(prevExists, forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            }
            SleepTimerShakeExtender.shared.resetCooldownForTesting()
        }
        UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        SleepTimerShakeExtender.shared.resetCooldownForTesting()

        XCTAssertFalse(player.sleepTimerShakeToExtend, "Shake-to-extend must stay OFF by default")

        let now = Date()
        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now), "Shake must do nothing while disabled")

        player.sleepTimerShakeToExtend = true
        player.scheduleSleep(until: now.addingTimeInterval(20 * 60))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now))

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertTrue(player.handleSleepTimerShakeExtension(now: now))
        let extendedEnd = try XCTUnwrap(player.sleepTimerEndDate)
        XCTAssertGreaterThan(extendedEnd.timeIntervalSince(now), 14 * 60)

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now.addingTimeInterval(1)))
    }

    /// 摇一摇的传感器只在定时最后 5 分钟、正在播放时开:更早的先等着,暂停、取消、关开关、摇一下延长到窗口之外
    /// 都关掉,继续播放时回到窗口里再开。模拟器没有传感器,这里看判下来的结果(`SleepTimerShakeExtender.listening`)。
    func testSleepTimerShakeSensorListensOnlyInTheClosingWindowWhilePlaying() throws {
        let player = try makePlayer()
        let extender = SleepTimerShakeExtender.shared
        let prevExists = UserDefaults.standard.object(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        cleanups.append {
            player.cancelSleep()
            player.isPlaying = false
            if let prevExists {
                UserDefaults.standard.set(prevExists, forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            }
            SleepTimerShakeExtender.shared.resetCooldownForTesting()
        }
        SleepTimerShakeExtender.shared.resetCooldownForTesting()

        player.sleepTimerShakeToExtend = true
        player.isPlaying = true
        #if os(iOS)
        player.scheduleSleep(until: Date().addingTimeInterval(20 * 60))
        guard case .waiting(let delay) = extender.listening else {
            return XCTFail("a 20-minute timer waits for its last 5 minutes, got \(extender.listening)")
        }
        XCTAssertEqual(delay, 15 * 60, accuracy: 5)

        player.scheduleSleep(until: Date().addingTimeInterval(4 * 60))
        XCTAssertEqual(extender.listening, .listening)
        player.isPlaying = false
        XCTAssertEqual(extender.listening, .off, "paused: the sensor is off")
        player.isPlaying = true
        XCTAssertEqual(extender.listening, .listening, "resumed inside the window: on again")

        XCTAssertTrue(player.handleSleepTimerShakeExtension())
        guard case .waiting = extender.listening else {
            return XCTFail("a shake that extends past the window turns the sensor off, got \(extender.listening)")
        }

        player.scheduleSleep(until: Date().addingTimeInterval(60))
        XCTAssertEqual(extender.listening, .listening)
        player.cancelSleep()
        XCTAssertEqual(extender.listening, .off, "cancelled")

        player.scheduleSleep(until: Date().addingTimeInterval(60))
        XCTAssertEqual(extender.listening, .listening)
        player.sleepTimerShakeToExtend = false
        XCTAssertEqual(extender.listening, .off, "switched off")
        #else
        // Mac 没有运动传感器,也不给这个开关:定时排在哪儿,传感器都一直关着。
        for minutes in [20.0, 4, 1] {
            player.scheduleSleep(until: Date().addingTimeInterval(minutes * 60))
            XCTAssertEqual(extender.listening, .off, "no motion sensor on Mac (\(minutes) min)")
        }
        #endif
    }

    #if os(iOS)
    /// 传感器在后台队列上回调:处理闭包不能带主 actor 隔离,否则第一份数据到达就断言闪退。
    func testSleepTimerShakeMotionHandlerRunsOffTheMainActor() async {
        await Task.detached {
            let handler = SleepTimerShakeExtender.motionHandler { XCTFail("no motion must not extend the timer") }
            handler(nil, nil)
        }.value
    }
    #endif

    func testSleepWakeAutoRewindRewindsSpokenWordOnImmediateResumeAndClearsAfterManualSeek() throws {
        let player = try makePlayer()
        cleanups.append {
            PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        }

        player.playbackSettings.spokenWordSmartRewindEnabled = true
        player.playbackSettings.spokenWordSmartRewindLimitSeconds = 60

        let song = Song(
            id: "sleep-wake-\(UUID().uuidString)",
            title: "Chapter 1",
            albumTitle: "Audiobook",
            artistName: "Author",
            duration: 1800,
            fileFormat: .m4a,
            filePath: "/tmp/sleep-wake.m4b",
            sourceID: "local-test",
            genre: "Audiobook"
        )
        player.currentSong = song
        player.currentItemIsSpokenWord = true
        player.isPlaying = false
        player.isAtTrackEnd = false
        player.spokenWordStoppedAt = (song.id, Date())

        PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))

        PodcastPlaybackState.shared.sleepTimerPausedSongID = song.id
        let target = try XCTUnwrap(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))
        XCTAssertEqual(target, 570, accuracy: 0.5)

        player.currentTime = 600
        player.noteSpokenWordSeekWhilePaused(to: 750, isRecovery: false)
        XCTAssertNil(PodcastPlaybackState.shared.sleepTimerPausedSongID)
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: song, from: 750, seeksInPlace: false))

        // 局域网控制端会发来 NaN、无穷大或离谱大的跳转时间:记日志这一步不能触发整数转换陷阱。
        for target in [TimeInterval.nan, .infinity, 1e30] { player.noteSpokenWordChapterRepeatSeek(to: target) }
        XCTAssertEqual(player.currentTime, 600, accuracy: 0.001)
    }
}

private final class InMemoryCloudKVSStore: CloudKeyValueStore, @unchecked Sendable {
    var dictionaryRepresentation: [String: Any] = [:]
    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) { dictionaryRepresentation[key] = value }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { (dictionaryRepresentation[key] as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    @discardableResult func synchronize() -> Bool { true }
}
