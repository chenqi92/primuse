import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// DL3:场景先于「可用」变成活跃时回前台的续扫与目录拓扑判断、服务端镜像刷新那一轮的评分续传与专辑 / 艺人收藏推送、
/// 以及整库快照从目录导出写进临时文件再映射回来的等价性。
@MainActor
final class NeverLoadedSessionLoadersTests: LibraryReleasedTwinTestCase {
    // MARK: A — the launch race

    func testSceneActivationBeforeUsableDecidesOnceUsable() async throws {
        let songs = Self.fixture(prefix: "act")
        let fixture = try await launchFixture("act", songs: songs)
        final class Calls { var resumed = 0; var rebuilt = 0; var usableWhenRebuilt = false }
        let calls = Calls()
        let library = await launch(try copyOfDirectory(fixture.directory, "act-race"), unloaded: true) { library in
            XCTAssertTrue(library.isInUnloadedLaunchWindow, "before publish")
            XCTAssertFalse(library.isUsable)
            library.resumeScansOnSceneActivation(
                isStartupStateReady: { false }, whenStartupStateReady: {}, hasResumableScanWork: { false },
                resume: { calls.resumed += 1 }
            )
            library.startFolderTopologyRebuildsOnSceneActivation(mayNeedRebuild: { true }) {
                calls.rebuilt += 1
                calls.usableWhenRebuilt = library.isUsable
            }
            XCTAssertEqual(calls.rebuilt, 0, "nothing is decided before usable")
        }
        try await waitUntilUsable(library)
        for _ in 0..<150 where calls.rebuilt == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(library.isInUnloadedLaunchWindow)
        XCTAssertEqual(calls.rebuilt, 1, "the rebuild check runs once usable")
        XCTAssertTrue(calls.usableWhenRebuilt)
        XCTAssertEqual(calls.resumed, 0, "no resumable scan: nothing to resume")
    }

    func testSceneActivationWithResumableWorkResumesOnceUsable() async throws {
        let songs = Self.fixture(prefix: "acw")
        let fixture = try await launchFixture("acw", songs: songs)
        final class Calls { var resumed = 0; var rebuilt = 0 }
        let calls = Calls()
        let library = await launch(try copyOfDirectory(fixture.directory, "acw-work"), unloaded: true) { library in
            library.resumeScansOnSceneActivation(
                isStartupStateReady: { true }, whenStartupStateReady: {}, hasResumableScanWork: { true },
                resume: { calls.resumed += 1 }
            )
        }
        try await waitUntilUsable(library)
        for _ in 0..<150 where calls.resumed == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(calls.resumed, 1, "the scan resumes once usable")

        let second = await launch(try copyOfDirectory(fixture.directory, "acw-off"), unloaded: false) { library in
            library.startFolderTopologyRebuildsOnSceneActivation(mayNeedRebuild: { true }) { calls.rebuilt += 1 }
        }
        XCTAssertTrue(second.isUsable)
        for _ in 0..<150 where calls.rebuilt == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(calls.rebuilt, 1, "decided once usable")
    }

    // MARK: B — the mirror round: ratings

    func testServerRatingsResumeInTheMirrorRoundFromCatalog() async throws {
        let fixture = try await ratingFixture("rtg")
        for (step, directory, outbox, expected) in [
            ("confirmed and in the library", fixture.current.directory, fixture.current.outbox, 4),
            ("acknowledged after the last snapshot", fixture.stale.directory, fixture.stale.outbox, 2),
        ] {
            let reference = await launch(try copyOfDirectory(directory, "\(step.prefix(6))-loaded"), unloaded: false)
            let candidate = await launch(try copyOfDirectory(directory, "\(step.prefix(6))-unloaded"), unloaded: true)
            try await waitUntilUsable(candidate)
            for _ in 0..<250 where !candidate.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(candidate.appliesSmallStateWithoutTheModel, step)
            XCTAssertEqual(reference.allLibraryReviews.first { $0.subject == .song(fixture.rated[0]) }?.rating, 4,
                           "\(step): the snapshot on disk")
            let referenceRig = try makeRatingRig(reference, outbox: outbox, source: fixture.source)
            let candidateRig = try makeRatingRig(candidate, outbox: outbox, source: fixture.source)
            XCTAssertTrue(candidateRig.service.hasWorkToResume(sourceID: Self.sourceA), step)
            let acquired = Reasons()
            await candidateRig.service.resumeInMirrorRound(sourceID: Self.sourceA) { acquired.values.append($0) }
            await candidateRig.service.waitForPendingMutations(sourceID: Self.sourceA)
            XCTAssertEqual(acquired.values, [], "\(step): no hold")
            await referenceRig.service.resumeInMirrorRound(sourceID: Self.sourceA) { _ in XCTFail("reference: no acquire") }
            await referenceRig.service.waitForPendingMutations(sourceID: Self.sourceA)
            XCTAssertEqual(candidate.allLibraryReviews, reference.allLibraryReviews, "\(step): the same reviews")
            XCTAssertEqual(candidate.allLibraryReviews.first { $0.subject == .song(fixture.rated[0]) }?.rating,
                           expected, step)
            XCTAssertEqual(candidateRig.server.writes + referenceRig.server.writes, 0, "\(step): nothing uploaded")
            for rig in [referenceRig, candidateRig] { rig.defaults.removePersistentDomain(forName: rig.suite) }
        }
        fixture.defaults.removePersistentDomain(forName: fixture.suite)
    }

    // MARK: B — the mirror round: album and artist likes

    func testLocalCollectionLikesArePushedFromTheCatalog() async throws {
        var songs = Self.fixture(prefix: "clf")
        for track in 1...2 {
            songs.append(Song(
                id: "clf-wy-\(track)", title: "Wish \(track)", albumTitle: "Wish You Were Here", artistName: "Floyd",
                albumArtistName: "Floyd", trackNumber: track, discNumber: 1, duration: 300, fileFormat: .mp3,
                filePath: "/songs/clf-wy-\(track).mp3", sourceID: Self.sourceA
            ))
        }
        let reference = try makeLaunchedTwin("clf-loaded", songs: songs).library
        let candidate = try makeLaunchedTwin("clf-released", songs: songs).library
        let liveSet = try XCTUnwrap(reference.visibleAlbums.first { $0.title == "Live Set" })
        let floydAlbum = try XCTUnwrap(reference.visibleAlbums.first { $0.title == "Wish You Were Here" })
        let before = try await releaseForReal(candidate)
        let source = MusicSource(id: Self.sourceA, name: "Navidrome", type: .navidrome)

        func rounds(_ library: MusicLibrary, _ name: String, catalogOnly: Bool) async throws -> CollectionRounds {
            let favorites = LibraryFavoritesStore(fileURL: directory.appendingPathComponent("\(name)-favorites.json"))
            let suite = "dl3-\(name)-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let connector = CollectionConnector()
            let service = ServerCollectionFavoriteSyncService(
                sourcesProvider: { [source] }, connectorProvider: { _ in connector },
                songProvider: { entry, sourceID in
                    ServerCollectionFavoriteSyncService.librarySong(
                        for: entry, sourceID: sourceID, library: library, favorites: favorites
                    )
                },
                libraryCanAnswer: { !catalogOnly && library.isUsable },
                catalogSongProvider: ServerCollectionFavoriteSyncService.catalogSongProvider(library: library),
                favorites: favorites, defaults: defaults, localChangeDelay: .seconds(3600)
            )
            let acquired = Reasons()
            await service.refresh(source: source, applyFence: { true }) { acquired.values.append($0) }
            try await Task.sleep(for: .milliseconds(20))
            favorites.setLiked(true, album: floydAlbum)
            favorites.setLiked(true, album: liveSet)
            favorites.setLiked(true, album: Album(id: "nowhere", title: "Not In This Library", artistName: "Nobody"))
            favorites.setLiked(true, artistNamed: "Floyd")
            favorites.setLiked(true, artistNamed: "Ada")
            await service.refresh(source: source, applyFence: { true }) { acquired.values.append($0) }
            let pushed = await connector.setCalls
            let baseline = service.baseline(for: Self.sourceA)?.keys ?? []
            await service.refresh(source: source, applyFence: { true }) { acquired.values.append($0) }
            let afterThird = await connector.setCalls
            return CollectionRounds(pushed: pushed, baseline: baseline, acquired: acquired.values,
                                    thirdRoundCalls: afterThird.count - pushed.count)
        }
        let referenceRounds = try await rounds(reference, "clf-loaded", catalogOnly: false)
        let candidateRounds = try await rounds(candidate, "clf-released", catalogOnly: true)
        XCTAssertEqual(referenceRounds.pushed.map(\.itemID).sorted(),
                       ["server-album-of-clf-wy-1", "server-artist-floyd"], "two of the five are on this source")
        XCTAssertEqual(candidateRounds.pushed, referenceRounds.pushed, "the same server calls in the same order")
        XCTAssertEqual(candidateRounds.baseline, referenceRounds.baseline, "the same baseline")
        XCTAssertEqual(candidateRounds.acquired, [], "no hold")
        XCTAssertEqual(referenceRounds.acquired, [])
        XCTAssertEqual(candidateRounds.thirdRoundCalls, 0, "nothing left to push")
        assertNoLoadAndNoArrayRead(candidate, since: before, "collection likes from the catalog")
    }

    // MARK: C — where the whole-library export goes

    func testTheExportFromTheCatalogIsFileBackedWithTheSameBytes() async throws {
        let songs = Self.fixture(prefix: "exf")
        let library = try makeLaunchedTwin("exf", songs: songs).library
        library.setLiked(songID: songs[1].id, isLiked: true, propagatesServerMutation: false)
        _ = library.createPlaylist(name: "Kept", songIDs: [songs[0].id, songs[4].id])
        let limit = 64 * 1024 * 1024
        guard case .snapshot(let firstBytes) = await library.portableSnapshotIncludingSongs(byteLimit: limit) else {
            return XCTFail("the library exports")
        }
        let before = try await releaseForReal(library)
        func exportFiles() -> Set<String> {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
            return Set(names.filter { $0.hasPrefix("primuse-library-export-") })
        }
        let filesBefore = exportFiles()
        guard case .snapshot(let fileBacked) = await library.portableSnapshotIncludingSongs(byteLimit: limit) else {
            return XCTFail("the library exports from the catalog")
        }
        XCTAssertEqual(fileBacked, firstBytes, "the file-backed export has identical bytes")
        XCTAssertEqual(exportFiles().subtracting(filesBefore), [], "the temporary file is gone once mapped")
        LibraryCatalogExportOutput.keepsInMemoryForTesting = true
        defer { LibraryCatalogExportOutput.keepsInMemoryForTesting = false }
        guard case .snapshot(let inMemory) = await library.portableSnapshotIncludingSongs(byteLimit: limit) else {
            return XCTFail("the in-memory export")
        }
        LibraryCatalogExportOutput.keepsInMemoryForTesting = false
        XCTAssertEqual(inMemory, fileBacked, "the same bytes as the in-memory export")
        guard case .tooLarge = await library.portableSnapshotIncludingSongs(byteLimit: firstBytes.count - 1) else {
            return XCTFail("one byte short is too large")
        }
        XCTAssertEqual(exportFiles().subtracting(filesBefore), [], "no file left after a refusal")
        assertNoLoadAndNoArrayRead(library, since: before, "file-backed export")

        let preparedFromFile = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(fileBacked)
        LibraryCatalogExportOutput.keepsInMemoryForTesting = true
        let preparedInMemory = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(inMemory)
        LibraryCatalogExportOutput.keepsInMemoryForTesting = false
        XCTAssertEqual(preparedFromFile?.data, preparedInMemory?.data, "the upload's prepared snapshot is the same")
        XCTAssertNotNil(preparedFromFile)
        let big = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        XCTAssertEqual(LibraryCatalogExportOutput.fileBacked(big), big, "a large in-memory copy keeps its bytes")
        XCTAssertEqual(exportFiles().subtracting(filesBefore), [])
    }

    // MARK: - Rating fixture

    private struct RatingFixture {
        let source: MusicSource
        let rated: [String]
        let current: (directory: URL, outbox: Data?)
        let stale: (directory: URL, outbox: Data?)
        let defaults: UserDefaults
        let suite: String
    }

    private func ratingFixture(_ name: String) async throws -> RatingFixture {
        var songs = Self.fixture(prefix: name)
        let rated = (1...2).map { "\(name)-rt-\($0)" }
        for (index, id) in rated.enumerated() {
            songs.append(Song(
                id: id, title: "Rated \(index + 1)", albumTitle: "Ratings", artistName: "Rater", albumArtistName: "Rater",
                trackNumber: index + 1, discNumber: 1, duration: 200, fileFormat: .mp3,
                filePath: "/songs/\(id).mp3", sourceID: Self.sourceA
            ))
        }
        let (library, storage) = try makeLaunchedTwin(name, songs: songs)
        let source = MusicSource(id: Self.sourceA, name: "Navidrome", type: .navidrome, host: "ratings.invalid", username: "user")
        let suite = "dl3-ratings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let rig = RatingRig(library: library, source: source, defaults: defaults, suite: suite)
        rig.service.resume()
        library.updateLibraryReview(for: .song(rated[0]), rating: 4, comment: "")
        library.updateLibraryReview(for: .song(rated[1]), rating: 3, comment: "kept")
        await rig.service.waitForPendingMutations(sourceID: source.id)
        XCTAssertEqual(rig.server.writes, 2, "both ratings were uploaded and confirmed")
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        let current = (try copyOfDirectory(storage, "\(name)-current"), defaults.data(forKey: library.serverRatingStorageKey))
        await library.beginExternalSnapshotWrite()
        library.updateLibraryReview(for: .song(rated[0]), rating: 2, comment: "")
        await rig.service.waitForPendingMutations(sourceID: source.id)
        XCTAssertEqual(rig.server.writes, 3)
        let stale = (try copyOfDirectory(storage, "\(name)-stale"), defaults.data(forKey: library.serverRatingStorageKey))
        library.endExternalSnapshotWrite()
        return RatingFixture(source: source, rated: rated, current: current, stale: stale, defaults: defaults, suite: suite)
    }

    private func makeRatingRig(_ library: MusicLibrary, outbox: Data?, source: MusicSource) throws -> RatingRig {
        let suite = "dl3-ratings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(outbox, forKey: library.serverRatingStorageKey)
        return RatingRig(library: library, source: source, defaults: defaults, suite: suite)
    }
}

@MainActor
private final class Reasons {
    var values: [String] = []
}

private struct CollectionRounds {
    let pushed: [CollectionConnector.SetCall]
    let baseline: [String]
    let acquired: [String]
    let thirdRoundCalls: Int
}

@MainActor
private final class RatingRig {
    let sources = RatingSources()
    let server = RatingServer()
    let service: ServerRatingSyncService
    let defaults: UserDefaults
    let suite: String

    init(library: MusicLibrary, source: MusicSource, defaults: UserDefaults, suite: String) {
        self.defaults = defaults
        self.suite = suite
        sources.items[source.id] = source
        service = ServerRatingSyncService(sourceManager: server, sourcesStore: sources, library: library, defaults: defaults)
        library.serverRatingTargetProvider = { [weak service] in service?.target(for: $0) }
        library.ratingStateMutationHandler = { [weak service] in service?.localRatingDidChange($0) }
    }
}

@MainActor
private final class RatingSources: ServerFavoriteSourcesProviding {
    var items: [String: MusicSource] = [:]
    func source(id: String) -> MusicSource? { items[id] }
}

@MainActor
private final class RatingServer: ServerRatingManaging {
    var values: [ServerSongRatingTarget: Int] = [:]
    var writes = 0

    func fetchServerRating(target: ServerSongRatingTarget, source: MusicSource) async throws -> Int? {
        values[target].flatMap { $0 == 0 ? nil : $0 }
    }

    func setServerRating(target: ServerSongRatingTarget, source: MusicSource, rating: Int?) async throws -> Int? {
        writes += 1
        values[target] = rating ?? 0
        return rating
    }
}

private actor CollectionConnector: ServerCollectionFavoriteConnector {
    struct SetCall: Equatable, Sendable {
        let kind: LibraryFavoriteKind
        let itemID: String
        let isFavorite: Bool
    }

    let sourceID = "dual-write-a"
    private(set) var favorites: [ServerCollectionFavorite] = []
    private(set) var setCalls: [SetCall] = []

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] { favorites }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        ServerCollectionMembership(
            albumID: "server-album-of-\(songItemID)",
            artists: [
                ServerArtistReference(id: "server-artist-floyd", name: "Floyd"),
                ServerArtistReference(id: "server-artist-ada", name: "Ada"),
            ]
        )
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        setCalls.append(SetCall(kind: kind, itemID: itemID, isFavorite: isFavorite))
        if isFavorite {
            let names: (album: String, artist: String) = switch itemID {
            case "server-artist-floyd": ("", "Floyd")
            case "server-artist-ada": ("", "Ada")
            default: ("Wish You Were Here", "Floyd")
            }
            favorites.append(ServerCollectionFavorite(kind: kind, itemID: itemID, albumTitle: names.album, artistName: names.artist))
        } else {
            favorites.removeAll { $0.itemID == itemID }
        }
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        .init { $0.finish() }
    }
}
