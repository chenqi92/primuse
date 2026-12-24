import Foundation
import PrimuseKit
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
import Observation
import Vision
#endif
@testable import Primuse

@MainActor
final class LibraryFavoritesStoreTests: XCTestCase {
    func testFavoriteArtistCandidatesFollowSameCountReplacementsAndAlbumArtists() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FavoriteArtists-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        var song = Song(id: "song", title: "Track", albumTitle: "Album", artistName: "Singer",
                        albumArtistName: "Band", fileFormat: .mp3, filePath: "/song.mp3", sourceID: "s")
        library.addSongs([song], affectedSourceIDs: ["s"])
        await library.waitForPendingIndex()
        XCTAssertEqual(Set(library.favoriteArtistCandidates.map(\.name)), ["Singer", "Band"])
        XCTAssertEqual(library.favoriteArtistCandidates.count, 2)
        song.artistName = "New Singer"
        song.albumArtistName = "New Band"
        library.replaceSongs([song])
        await library.waitForPendingIndex()
        XCTAssertEqual(Set(library.favoriteArtistCandidates.map(\.name)), ["New Singer", "New Band"])
        song.albumArtistName = "New Singer"
        library.replaceSongs([song])
        await library.waitForPendingIndex()
        XCTAssertEqual(library.favoriteArtistCandidates.map(\.name), ["New Singer"])
        _ = await library.persistNowAndWait()
    }

    func testRestoringLikedCollectionPreservesSongsAndOtherCollections() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FavoriteCollectionRestore-\(UUID().uuidString)")
        let suite = "FavoriteCollectionRestore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let songs = (1...25).map {
            Song(id: "song-\($0)", title: "Song \($0)", fileFormat: .mp3,
                 filePath: "/items/\($0).mp3", sourceID: "emby-source")
        }
        library.addSongs(songs, affectedSourceIDs: ["emby-source"])
        library.ensurePlaylist(id: MusicLibrary.likedSongsPlaylistID, name: "Liked")
        library.add(songIDs: songs.map(\.id), toPlaylist: MusicLibrary.likedSongsPlaylistID)
        let regular = library.createPlaylist(name: "Existing playlist")
        let otherPin = QuickAccessPinReference(kind: .playlist, itemID: regular.id)
        defaults.set(LibraryPinStorage.encode([otherPin]), forKey: LibraryPinStorage.defaultsKey)
        let collection = FavoriteCollectionStore(
            defaults: defaults,
            favorites: LibraryFavoritesStore(fileURL: directory.appendingPathComponent("favorites.json"))
        )

        XCTAssertFalse(collection.isCollected(FavoriteCollectionStore.anchor, library: library))
        collection.restoreDefaultEntries(library: library)
        collection.restoreDefaultEntries(library: library)
        XCTAssertEqual(collection.references(library: library), [FavoriteCollectionStore.anchor, otherPin])
        XCTAssertTrue(songs.allSatisfy { library.isLiked(songID: $0.id) })
        collection.uncollect(FavoriteCollectionStore.anchor, library: library)
        XCTAssertFalse(collection.isCollected(FavoriteCollectionStore.anchor, library: library))
        XCTAssertTrue(songs.allSatisfy { library.isLiked(songID: $0.id) })
        collection.restoreDefaultEntries(library: library)
        XCTAssertEqual(collection.references(library: library), [FavoriteCollectionStore.anchor, otherPin])
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    private func makeStore(_ url: URL) -> LibraryFavoritesStore {
        LibraryFavoritesStore(fileURL: url)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryFavorites-\(UUID().uuidString).json")
    }

    func testTogglingAnAlbumPostsAChangeAndSurvivesAReload() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = makeStore(url)
        let album = Album(id: "a1", title: "Moonlight Etude", artistName: "Sean Tester")
        let posted = expectation(forNotification: .primuseLibraryFavoritesDidChange, object: nil) { note in
            (note.userInfo?["ids"] as? [String]) == [store.favoriteID(for: album)]
                && note.userInfo?["origin"] == nil
        }
        store.toggle(album)
        wait(for: [posted], timeout: 1)
        XCTAssertTrue(store.isLiked(album))
        XCTAssertTrue(store.hasLikedAlbums)
        XCTAssertFalse(store.hasLikedArtists)

        let reloaded = makeStore(url)
        XCTAssertTrue(reloaded.isLiked(album))
        // Same name, different case and a new album id: still the same favorite.
        XCTAssertTrue(reloaded.isLiked(Album(id: "a2", title: "moonlight etude", artistName: "SEAN TESTER")))

        reloaded.toggle(album)
        XCTAssertFalse(reloaded.isLiked(album))
        XCTAssertEqual(reloaded.allEntriesIncludingDeleted.count, 1, "unliking keeps a tombstone for iCloud")
    }

    func testPreparedFavoriteKeysTrackRenamedMetadataAndNewLikes() async {
        let store = LibraryFavoritesStore(fileURL: nil)
        let album = Album(id: "prewarmed-album", title: "First", artistName: "Singer")
        let artist = Artist(id: "prewarmed-artist", name: "Singer")
        await Task.detached { LibraryFavoritesStore.prepareKeys(albums: [album], artists: [artist]) }.value
        XCTAssertFalse(store.isLiked(album))
        store.setLiked(true, album: album)
        XCTAssertEqual(store.likedAlbums(in: [album]).map(\.id), [album.id])
        var renamed = album
        renamed.title = "Second"
        XCTAssertFalse(store.isLiked(renamed))
        XCTAssertTrue(store.isLiked(album))
    }

    func testRemoteChangesNeverOverrideANewerLocalEdit() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = makeStore(url)
        store.setLiked(true, artistNamed: "Testora")
        let id = store.favoriteID(forArtistNamed: "Testora")
        let local = try! XCTUnwrap(store.entry(id: id))

        let staleTombstone = LibraryFavorite(
            kind: .artist, albumTitle: "", artistName: "Testora",
            likedAt: local.likedAt, modifiedAt: local.modifiedAt.addingTimeInterval(-60),
            deletedAt: local.modifiedAt.addingTimeInterval(-60)
        )
        let remoteNote = expectation(forNotification: .primuseLibraryFavoritesDidChange, object: nil)
        remoteNote.isInverted = true
        store.applyRemote(staleTombstone)
        wait(for: [remoteNote], timeout: 0.2)
        XCTAssertTrue(store.isLiked(artistNamed: "Testora"))

        let freshTombstone = LibraryFavorite(
            kind: .artist, albumTitle: "", artistName: "Testora",
            likedAt: local.likedAt, modifiedAt: local.modifiedAt.addingTimeInterval(60),
            deletedAt: local.modifiedAt.addingTimeInterval(60)
        )
        let applied = expectation(forNotification: .primuseLibraryFavoritesDidChange, object: nil) { note in
            note.userInfo?["origin"] as? String == "remote"
        }
        store.applyRemote(freshTombstone)
        wait(for: [applied], timeout: 1)
        XCTAssertFalse(store.isLiked(artistNamed: "Testora"))

        store.removeRemote(id: id)
        XCTAssertNil(store.entry(id: id))
    }

    func testArtistQueriesKeepFollowingLocalAndRemoteChangesAfterCaching() throws {
        let store = LibraryFavoritesStore(fileURL: nil)
        let artist = Artist(id: "original", name: "Vélora")
        let renamed = Artist(id: "normalized", name: "VELORA")
        XCTAssertFalse(store.isLiked(artist))
        XCTAssertFalse(store.isLiked(renamed))

        store.toggle(artistNamed: artist.name)
        XCTAssertTrue(store.isLiked(artist))
        XCTAssertTrue(store.isLiked(renamed))
        XCTAssertEqual(store.likedArtists(in: [artist]), [artist])

        store.toggle(artistNamed: renamed.name)
        XCTAssertFalse(store.isLiked(artist))
        XCTAssertFalse(store.isLiked(renamed))

        let local = try XCTUnwrap(store.entry(id: store.favoriteID(for: artist)))
        store.applyRemote(LibraryFavorite(kind: .artist, albumTitle: "", artistName: artist.name,
            likedAt: local.likedAt, modifiedAt: local.modifiedAt.addingTimeInterval(60)))
        XCTAssertTrue(store.isLiked(artist))
        XCTAssertTrue(store.isLiked(renamed))
        store.removeRemote(id: local.id)
        XCTAssertFalse(store.isLiked(artist))
        XCTAssertFalse(store.isLiked(renamed))
    }

    func testLikedAlbumsAreNewestFirstAndSkipAlbumsNotInTheLibrary() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = makeStore(url)
        let first = Album(id: "1", title: "First", artistName: "A")
        let second = Album(id: "2", title: "Second", artistName: "B")
        let missing = Album(id: "3", title: "Missing", artistName: "C")
        store.setLiked(true, album: first)
        store.setLiked(true, album: missing)
        Thread.sleep(forTimeInterval: 0.01)
        store.setLiked(true, album: second)
        XCTAssertEqual(store.likedAlbums(in: [first, second]).map(\.id), ["2", "1"])

        let pruned = store.pruneTombstones(before: Date().addingTimeInterval(60))
        XCTAssertTrue(pruned.isEmpty, "only unliked entries are pruned")
        store.setLiked(false, album: missing)
        XCTAssertEqual(store.pruneTombstones(before: Date().addingTimeInterval(60)), [store.favoriteID(for: missing)])
    }
}

@MainActor
final class LibraryCollectionRenameTests: XCTestCase {
    private func makeLibrary() async -> (MusicLibrary, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CollectionRename-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: directory)
        let songs = ["a", "b"].map { id in
            Song(id: id, title: id, albumTitle: "Old Title", artistName: "Artist",
                 albumArtistName: "Artist", fileFormat: .mp3, filePath: "/\(id).mp3", sourceID: "s")
        }
        library.addSongs(songs, affectedSourceIDs: ["s"])
        await library.waitForPendingIndex()
        return (library, directory)
    }

    func testRenamingAWholeAlbumIsReportedAndTheFavoriteFollows() async throws {
        let (library, directory) = await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reported: [MusicLibrary.CollectionRename] = []
        library.collectionRenameHandler = { reported += $0 }
        let renamed = library.songs.map { song -> Song in
            var song = song
            song.albumTitle = "New Title"
            return song
        }
        library.replaceSongs(renamed)
        XCTAssertEqual(reported, [MusicLibrary.CollectionRename(
            kind: .album, fromTitle: "Old Title", fromArtist: "Artist", toTitle: "New Title", toArtist: "Artist"
        )])

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RenameFavorites-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LibraryFavoritesStore(fileURL: url)
        store.setLiked(true, album: Album(id: "old", title: "Old Title", artistName: "Artist"))
        store.applyCollectionRenames(reported)
        XCTAssertTrue(store.isLiked(Album(id: "new", title: "New Title", artistName: "Artist")))
    }

    func testMovingOneSongToAnotherAlbumIsNotARename() async throws {
        let (library, directory) = await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reported: [MusicLibrary.CollectionRename] = []
        library.collectionRenameHandler = { reported += $0 }
        var moved = try XCTUnwrap(library.song(id: "a"))
        moved.albumTitle = "Somewhere Else"
        library.replaceSong(moved)
        XCTAssertTrue(reported.isEmpty)
    }
}

@MainActor
final class ServerCollectionFavoriteSyncServiceTests: XCTestCase {
    private func makeFixture(
        libraryCanAnswer: @escaping @MainActor () -> Bool = { true }
    ) -> (LibraryFavoritesStore, FakeCollectionFavoriteConnector, ServerCollectionFavoriteSyncService, UserDefaults, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CollectionFavorites-\(UUID().uuidString).json")
        let store = LibraryFavoritesStore(fileURL: url)
        let suite = "CollectionFavoritesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let connector = FakeCollectionFavoriteConnector()
        let source = MusicSource(id: "nav", name: "Navidrome", type: .navidrome)
        let service = ServerCollectionFavoriteSyncService(
            sourcesProvider: { [source] },
            connectorProvider: { _ in connector },
            songProvider: { entry, _ in
                Song(id: "song-\(entry.albumTitle)", title: "T", fileFormat: .mp3,
                     filePath: "/songs/server-song-1.mp3", sourceID: "nav")
            },
            libraryCanAnswer: libraryCanAnswer,
            favorites: store,
            defaults: defaults,
            localChangeDelay: .seconds(3600)
        )
        return (store, connector, service, defaults, url)
    }

    func testFirstSyncImportsServerFavoritesWithoutPushingLocalOnes() async throws {
        let (store, connector, service, _, url) = makeFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        await connector.setFavorites([
            ServerCollectionFavorite(kind: .album, itemID: "al-1", albumTitle: "Moonlight Etude", artistName: "Sean Tester"),
            ServerCollectionFavorite(kind: .artist, itemID: "ar-1", albumTitle: "", artistName: "Testora"),
        ])
        store.setLiked(true, album: Album(id: "x", title: "Local Only", artistName: "Someone"))

        await service.syncAllNow()

        XCTAssertTrue(store.isLiked(Album(id: "y", title: "moonlight etude", artistName: "sean tester")))
        XCTAssertTrue(store.isLiked(artistNamed: "Testora"))
        let calls = await connector.setCalls
        XCTAssertTrue(calls.isEmpty, "the first sync never pushes existing local likes")
        XCTAssertEqual(service.baseline(for: "nav")?.keys.count, 2)
    }

    func testLocalChangesArePushedAndServerRemovalsComeBack() async throws {
        let (store, connector, service, _, url) = makeFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        await connector.setFavorites([
            ServerCollectionFavorite(kind: .album, itemID: "al-1", albumTitle: "Moonlight Etude", artistName: "Sean Tester"),
        ])
        await service.syncAllNow()

        try await Task.sleep(for: .milliseconds(20))
        let liked = Album(id: "z", title: "25", artistName: "Testora")
        store.setLiked(true, album: liked)
        await service.syncAllNow()
        var calls = await connector.setCalls
        XCTAssertEqual(calls.last?.itemID, "server-album-of-server-song-1")
        XCTAssertEqual(calls.last?.isFavorite, true)

        // Unstarred in another client.
        let remaining = await connector.favorites.filter { $0.itemID != "al-1" }
        await connector.setFavorites(remaining)
        await service.syncAllNow()
        XCTAssertFalse(store.isLiked(Album(id: "y", title: "Moonlight Etude", artistName: "Sean Tester")))
        XCTAssertTrue(store.isLiked(liked))

        // A failed push is retried on the next pass.
        try await Task.sleep(for: .milliseconds(20))
        store.setLiked(false, album: liked)
        await connector.setFailing(true)
        await service.syncAllNow()
        let stillStarred = await connector.favorites.contains { $0.albumTitle == "25" }
        XCTAssertTrue(stillStarred)
        await connector.setFailing(false)
        await service.syncAllNow()
        calls = await connector.setCalls
        XCTAssertEqual(calls.last?.isFavorite, false)
        let unstarred = await connector.favorites.contains { $0.albumTitle == "25" }
        XCTAssertFalse(unstarred)
    }

    /// 歌曲模型不在内存里时查不到这个源上的歌(P3 步骤 6c):本机新的喜欢这一轮不推,也不会因为对账时刻盖过它,
    /// 下一轮被当成服务端删掉的、在本机取消;模型回来之后照常推上去。
    func testALocalLikeIsKeptAndPushedLaterWhileTheLibraryCannotFindItsSongs() async throws {
        final class Answer { var canAnswer = true }
        let answer = Answer()
        let (store, connector, service, _, url) = makeFixture(libraryCanAnswer: { answer.canAnswer })
        defer { try? FileManager.default.removeItem(at: url) }
        await service.syncAllNow()

        try await Task.sleep(for: .milliseconds(20))
        let liked = Album(id: "z", title: "25", artistName: "Testora")
        store.setLiked(true, album: liked)
        answer.canAnswer = false
        await service.syncAllNow()
        await service.syncAllNow()
        var calls = await connector.setCalls
        XCTAssertTrue(calls.isEmpty, "nothing is pushed while the library cannot answer")
        XCTAssertTrue(store.isLiked(liked), "and the like is not taken for a removal on the server")

        answer.canAnswer = true
        await service.syncAllNow()
        calls = await connector.setCalls
        XCTAssertEqual(calls.last?.itemID, "server-album-of-server-song-1")
        XCTAssertEqual(calls.last?.isFavorite, true)
        XCTAssertTrue(store.isLiked(liked))
    }

    /// 7e:镜像刷新那一轮,歌曲模型不在内存里时只在本机有要推上去的喜欢时才占用(从这个源上的歌反查服务端 id
    /// 要整库那一层);第一次对账、带回服务端改动的一轮、没变的一轮都不占用。占用之后照常推上去。
    func testTheMirrorRoundTakesTheSongModelOnlyToPushALocalLike() async throws {
        final class Model { var loaded = false; var acquisitions = 0 }
        let model = Model()
        let (store, connector, service, _, url) = makeFixture(libraryCanAnswer: { model.loaded })
        defer { try? FileManager.default.removeItem(at: url) }
        let source = MusicSource(id: "nav", name: "Navidrome", type: .navidrome)
        let acquire: @MainActor (String) async -> Void = { _ in
            model.acquisitions += 1
            model.loaded = true
        }
        await connector.setFavorites([
            ServerCollectionFavorite(kind: .album, itemID: "al-1", albumTitle: "Moonlight Etude", artistName: "Sean Tester"),
        ])
        await service.refresh(source: source, applyFence: { true }, acquireSongModel: acquire)
        XCTAssertTrue(store.isLiked(Album(id: "y", title: "Moonlight Etude", artistName: "Sean Tester")), "imported without the model")
        await service.refresh(source: source, applyFence: { true }, acquireSongModel: acquire)
        let removed = await connector.favorites.filter { $0.itemID != "al-1" }
        await connector.setFavorites(removed)
        await service.refresh(source: source, applyFence: { true }, acquireSongModel: acquire)
        XCTAssertFalse(store.isLiked(Album(id: "y", title: "Moonlight Etude", artistName: "Sean Tester")), "a server removal lands too")
        XCTAssertEqual(model.acquisitions, 0, "first, unchanged and server-only rounds take no hold")

        try await Task.sleep(for: .milliseconds(20))
        let liked = Album(id: "z", title: "25", artistName: "Testora")
        store.setLiked(true, album: liked)
        await service.refresh(source: source, applyFence: { true }, acquireSongModel: acquire)
        XCTAssertEqual(model.acquisitions, 1, "a like to push takes the model once")
        let calls = await connector.setCalls
        XCTAssertEqual(calls.last?.itemID, "server-album-of-server-song-1")
        XCTAssertEqual(calls.last?.isFavorite, true)

        model.loaded = false
        await service.refresh(source: source, applyFence: { true }, acquireSongModel: acquire)
        XCTAssertEqual(model.acquisitions, 1, "nothing left to push: no hold")
    }

    func testALikeMadeWhileAPassIsPushingIsPushedByTheNextPass() async throws {
        let (store, connector, service, _, url) = makeFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        await service.syncAllNow()

        try await Task.sleep(for: .milliseconds(20))
        store.setLiked(true, album: Album(id: "a", title: "25", artistName: "Testora"))
        let late = Album(id: "b", title: "21", artistName: "Testora")
        await connector.setOnSet { await MainActor.run { store.setLiked(true, album: late) } }
        await service.syncAllNow()
        await connector.setOnSet(nil)
        await service.syncAllNow()

        let calls = await connector.setCalls
        XCTAssertEqual(calls.count, 2, "the like made mid-pass must not be mistaken for an already synced one")
        XCTAssertTrue(calls.allSatisfy(\.isFavorite))
    }
}

private actor FakeCollectionFavoriteConnector: ServerCollectionFavoriteConnector {
    struct SetCall: Equatable {
        let kind: LibraryFavoriteKind
        let itemID: String
        let isFavorite: Bool
    }

    let sourceID = "nav"
    private(set) var favorites: [ServerCollectionFavorite] = []
    private(set) var setCalls: [SetCall] = []
    private var failing = false
    private var onSet: (@Sendable () async -> Void)?

    func setFavorites(_ favorites: [ServerCollectionFavorite]) { self.favorites = favorites }
    func setFailing(_ failing: Bool) { self.failing = failing }
    func setOnSet(_ hook: (@Sendable () async -> Void)?) { onSet = hook }

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] { favorites }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        ServerCollectionMembership(
            albumID: "server-album-of-\(songItemID)",
            artists: [ServerArtistReference(id: "server-artist", name: "Testora")]
        )
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        guard !failing else { throw URLError(.timedOut) }
        await onSet?()
        setCalls.append(SetCall(kind: kind, itemID: itemID, isFavorite: isFavorite))
        if isFavorite {
            favorites.append(ServerCollectionFavorite(kind: kind, itemID: itemID, albumTitle: "25", artistName: "Testora"))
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

#if os(iOS) && DEBUG
@MainActor
final class ArtistListNavigationPerformanceTests: XCTestCase {
    func testListNavigationBuildsOnlyNearbyArtistRows() async throws {
        try await verifyNavigation(layout: .list)
    }

    func testGridNavigationBuildsOnlyNearbyArtistRows() async throws {
        try await verifyNavigation(layout: .grid)
    }

    private func verifyNavigation(layout: ArtistLayoutMode) async throws {
        let suite = "ArtistNavigation-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(layout.rawValue, forKey: ArtistLayoutMode.storageKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.addSongs((0..<5_000).map { index in
            Song(id: "navigation-\(index)", title: "Track \(index)", albumTitle: "Album \(index)",
                 artistName: String(format: "Navigation Artist %05d", index), duration: 180,
                 fileFormat: .mp3, filePath: "\(index).mp3", sourceID: suite)
        }, indexMaintenance: .deferredIncremental)
        await library.waitForPendingIndex()
        XCTAssertEqual(library.visibleArtists.count, 5_000)
        let player = AudioPlayerService(library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Browsing must not start playback") })
        let manager = SourceManager(sourcesProvider: { [] })
        let intelligence = MusicIntelligenceService(settingsStore: AISettingsStore(defaults: defaults),
                                                     recommendationReuseDefaults: defaults)
        let radio = RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json"))
        // 资料库入口与有声书卡片要读源的列表(`SourcesStore`);没给时整个页面在首次求值就断言失败。
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let probe = ArtistNavigationProbe()
        var builtIDs = Set<String>()
        var labelBuilds = 0
        ArtistListRenderDiagnostics.didBuildLabel = { id in
            builtIDs.insert(id)
            labelBuilds += 1
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: ArtistNavigationHarness(probe: probe)
            .environment(library).environment(player).environment(manager).environment(intelligence)
            .environment(radio).environment(sources).environment(ThemeService())
            .environment(\.appNavigationMode, .standard)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .defaultAppStorage(defaults))
        window.rootViewController = host
        window.isHidden = false
        defer {
            ArtistListRenderDiagnostics.didBuildLabel = nil
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }
        addTeardownBlock { [weak library] in
            if library == nil { try? FileManager.default.removeItem(at: directory) }
        }
        try await Task.sleep(for: .milliseconds(400))
        for visit in 1...2 {
            builtIDs.removeAll()
            labelBuilds = 0
            let start = ContinuousClock.now
            withAnimation { probe.deepLink = .section(.artists) }
            try await waitUntil { probe.activeSection == .artists }
            try await Task.sleep(for: .milliseconds(350))
            print("Artist navigation \(layout.rawValue) visit=\(visit) enter unique=\(builtIDs.count) builds=\(labelBuilds) elapsed=\(start.duration(to: .now))")
            XCTAssertGreaterThan(builtIDs.count, 0)
            XCTAssertLessThan(builtIDs.count, 150, "Entering a 5,000-artist library must not construct every row")
            builtIDs.removeAll()
            labelBuilds = 0
            withAnimation {
                NotificationCenter.default.post(name: LibraryDebugNavigation.notification,
                    object: LibraryDebugNavigation.Request(section: .artists, target: nil))
            }
            try await waitUntil { probe.activeSection == nil }
            try await Task.sleep(for: .milliseconds(350))
            print("Artist navigation \(layout.rawValue) visit=\(visit) return unique=\(builtIDs.count) builds=\(labelBuilds)")
            XCTAssertLessThan(builtIDs.count, 150, "Returning to the hub must not reconstruct offscreen artist rows")
            probe.deepLink = nil
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(predicate(), "Navigation did not reach the expected page")
    }
}

@MainActor @Observable
private final class ArtistNavigationProbe {
    var deepLink: LibraryDeepLink?
    var activeSection: LibrarySection?
}

private struct ArtistNavigationHarness: View {
    @Bindable var probe: ArtistNavigationProbe

    var body: some View {
        LibraryView(deepLink: $probe.deepLink) { probe.activeSection = $0 }
    }
}

@MainActor
final class LibraryFolderNavigationTests: XCTestCase {
    func testOpeningFolderSettlesWithoutRepeatedToolbarUpdates() async throws {
        let suite = "FolderNavigation-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let browseKey = LibrarySongBrowseModePreference.storageKey
        let previousBrowseMode = UserDefaults.standard.object(forKey: browseKey)
        for store in [UserDefaults.standard, defaults] { store.set(LibrarySongBrowseMode.folder.rawValue, forKey: browseKey) }
        defer {
            UserDefaults.standard.set(previousBrowseMode, forKey: browseKey)
            defaults.removePersistentDomain(forName: suite)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        sources.add(MusicSource(id: suite, name: "Music", type: .local,
            extraConfig: MusicSource.encodeScannedDirectories(["/music"], into: nil, type: .local)))
        library.addSongs((0..<1964).map { index in
            Song(id: "folder-\(index)", title: index == 1963 ? "Zenith Song" : "Track \(index)", albumTitle: "Album", artistName: "Artist",
                 trackNumber: index + 1, duration: 180, fileFormat: .mp3,
                 filePath: "/music/Album/\(index).mp3", sourceID: suite)
        })
        await library.waitForPendingIndex()
        guard await library.catalogHost?.waitUntilAuthoritativeWritesCommitted() == true else { return XCTFail("Catalog not ready") }
        let services = AppServices.shared
        let probe = FolderNavigationProbe()
        var folderBuilds = 0
        SongListRenderDiagnostics.didBuildFolder = { _ in folderBuilds += 1 }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: FolderNavigationHarness(probe: probe)
            .environment(library).environment(sources).environment(services.playerService)
            .environment(services.sourceManager).environment(services.scanService)
            .environment(services.metadataBackfill).environment(services.scraperService)
            .environment(services.scraperSettingsStore).environment(services.themeService)
            .environment(services.batchRemoval).environment(services.musicIntelligence)
            .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
            .environment(\.appNavigationMode, .standard).defaultAppStorage(defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            SongListRenderDiagnostics.didBuildFolder = nil
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }
        addTeardownBlock { [weak library] in
            if library == nil { try? FileManager.default.removeItem(at: directory) }
        }
        try await Task.sleep(for: .milliseconds(400))
        probe.request = SongLibraryLocationRequest(songID: "folder-1963")
        _ = try await waitForNavigationCount(atLeast: 2, in: host)
        XCTAssertGreaterThan(folderBuilds, 0, "The request must navigate into the real folder page")
        try await waitForOrderedOCR(["Zenith Song"], in: window, message: "Show in Library must reach the last song")
        XCTAssertLessThan(folderBuilds, 30, "Opening a folder must let the main run loop settle")
        let settledBuilds = folderBuilds
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(folderBuilds - settledBuilds, 2, "An untouched toolbar must settle")
        let lists = allViews(in: window).compactMap { $0 as? UIScrollView }
        let scroll = try XCTUnwrap(lists.max { $0.contentSize.height < $1.contentSize.height })
        let height = scroll.contentSize.height // 行高边滚边量,总高会差一点:停在末尾要按此刻的总高算
        for fraction: CGFloat in [0, 0.42, 0.85, 0.2, 0.65, 1] {
            scroll.setContentOffset(CGPoint(x: 0, y: fraction * (scroll.contentSize.height - scroll.bounds.height)), animated: false)
            try await Task.sleep(for: .milliseconds(25))
            XCTAssertEqual(scroll.contentSize.height, height, accuracy: height * 0.02)
        }
        try await waitForOrderedOCR(["Zenith Song"], in: window, message: "Scrubbing back to the end must restore the last row")
    }

    func testDeepFolderSortDirectionTakesEffectWhileRootSongListIsOffScreen() async throws {
        let suite = "DeepFolderSort-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let browseKey = LibrarySongBrowseModePreference.storageKey
        let followsKey = LibraryFolderSongOrderPreference.followsListSortKey
        let sortKey = LibrarySongSortOrderPreference.storageKey
        let previousBrowse = UserDefaults.standard.object(forKey: browseKey)
        let previousFollows = UserDefaults.standard.object(forKey: followsKey)
        let previousSort = UserDefaults.standard.object(forKey: sortKey)
        for store in [UserDefaults.standard, defaults] {
            store.set(LibrarySongBrowseMode.folder.rawValue, forKey: browseKey)
            store.set(true, forKey: followsKey)
            store.set(LibrarySongSortOrder.title.rawValue, forKey: sortKey)
        }
        defer {
            UserDefaults.standard.set(previousBrowse, forKey: browseKey)
            UserDefaults.standard.set(previousFollows, forKey: followsKey)
            UserDefaults.standard.set(previousSort, forKey: sortKey)
            defaults.removePersistentDomain(forName: suite)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        sources.add(MusicSource(id: suite, name: "SourceRoot", type: .webdav,
            extraConfig: MusicSource.encodeScannedDirectories(["/music"], into: nil, type: .webdav)))
        let seedL1 = Song(id: "seed-l1", title: "SeedOne", albumTitle: "L1", artistName: "Artist",
                          trackNumber: 1, duration: 180, fileFormat: .mp3,
                          filePath: "/music/Level1/seed1.mp3", sourceID: suite)
        let seedL2 = Song(id: "seed-l2", title: "SeedTwo", albumTitle: "L2", artistName: "Artist",
                          trackNumber: 1, duration: 180, fileFormat: .mp3,
                          filePath: "/music/Level1/Level2/seed2.mp3", sourceID: suite)
        let seedL3 = Song(id: "seed-l3", title: "SeedThree", albumTitle: "L3", artistName: "Artist",
                          trackNumber: 1, duration: 180, fileFormat: .mp3,
                          filePath: "/music/Level1/Level2/Level3/seed3.mp3", sourceID: suite)
        let tracks: [(id: String, title: String, track: Int)] = [
            ("s-c", "CharlieSong", 1),
            ("s-a", "AlphaSong", 2),
            ("s-d", "DeltaSong", 3),
            ("s-b", "BravoSong", 4),
        ]
        var songs: [Song] = [seedL1, seedL2, seedL3] + tracks.map { item in
            Song(id: item.id, title: item.title, albumTitle: "DeepAlbum", artistName: "Artist",
                 trackNumber: item.track, duration: 180, fileFormat: .mp3,
                 filePath: "/music/Level1/Level2/Level3/DeepAlbum/\(item.id).mp3", sourceID: suite)
        }
        for sub in ["SubAlpha", "SubBravo", "SubCharlie"] {
            songs.append(Song(
                id: "sub-\(sub)", title: "Nested-\(sub)", albumTitle: sub, artistName: "Artist",
                trackNumber: 1, duration: 180, fileFormat: .mp3,
                filePath: "/music/Level1/Level2/Level3/DeepAlbum/\(sub)/nested.mp3", sourceID: suite
            ))
        }
        library.addSongs(songs, affectedSourceIDs: [suite])
        await library.waitForPendingIndex()
        await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let services = AppServices.shared
        let probe = FolderNavigationProbe()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: FolderNavigationHarness(probe: probe)
            .environment(library).environment(sources).environment(player)
            .environment(services.sourceManager).environment(services.scanService)
            .environment(services.metadataBackfill).environment(services.scraperService)
            .environment(services.scraperSettingsStore).environment(services.themeService)
            .environment(services.batchRemoval).environment(services.musicIntelligence)
            .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
            .environment(\.appNavigationMode, .standard)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .defaultAppStorage(defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }
        addTeardownBlock { [weak library] in
            if library == nil { try? FileManager.default.removeItem(at: directory) }
        }

        try await Task.sleep(for: .milliseconds(400))
        probe.request = SongLibraryLocationRequest(songID: "s-a")
        let nav = try await waitForNavigationCount(atLeast: 2, in: host)
        XCTAssertGreaterThanOrEqual(nav.viewControllers.count, 2, "Should push deep folder onto NavigationStack")
        XCTAssertNil(nav.viewControllers.first?.viewIfLoaded?.window, "Root SongListView must be off-window")

        let expectedAscSubs = ["SubAlpha", "SubBravo", "SubCharlie"]
        let expectedDescSubs = Array(expectedAscSubs.reversed())
        let expectedAscSongs = ["AlphaSong", "BravoSong", "CharlieSong", "DeltaSong"]
        let expectedDescSongs = Array(expectedAscSongs.reversed())

        try await waitForOrderedOCR(expectedAscSubs, in: window, message: "initial ascending subfolders")
        try await waitForOrderedOCR(expectedAscSongs, in: window, message: "initial ascending songs")

        try await invokeToolbarSortAction(systemImage: "arrow.down", in: nav)
        XCTAssertEqual(LibrarySongSortOrderPreference.load(), .titleDescending)
        try await waitForOrderedOCR(expectedDescSubs, in: window, message: "descending subfolders in deep folder")
        try await waitForOrderedOCR(expectedDescSongs, in: window, message: "descending songs in deep folder")

        try await invokeToolbarSortAction(systemImage: "arrow.up", in: nav)
        XCTAssertEqual(LibrarySongSortOrderPreference.load(), .title)
        try await waitForOrderedOCR(expectedAscSubs, in: window, message: "re-ascending subfolders in deep folder")
        try await waitForOrderedOCR(expectedAscSongs, in: window, message: "re-ascending songs in deep folder")
    }

    private func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = findNavigationController(in: child) { return nav }
        }
        return nil
    }

    private func waitForNavigationCount(atLeast expected: Int, in root: UIViewController) async throws -> UINavigationController {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let nav = findNavigationController(in: root), nav.viewControllers.count >= expected, nav.transitionCoordinator == nil {
                try await Task.sleep(for: .milliseconds(80))
                return nav
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        let nav = try XCTUnwrap(findNavigationController(in: root))
        XCTAssertGreaterThanOrEqual(nav.viewControllers.count, expected)
        return nav
    }

    private func allViews(in root: UIView) -> [UIView] {
        var result: [UIView] = [root]
        for sub in root.subviews where !sub.isHidden && sub.alpha > 0.01 {
            result.append(contentsOf: allViews(in: sub))
        }
        return result
    }

    private func performAction(_ action: UIAction, sender: Any? = nil) {
        let sel = NSSelectorFromString("performWithSender:target:")
        if action.responds(to: sel) { _ = action.perform(sel, with: sender, with: nil) }
    }

    private func allResponders(in window: UIWindow) -> [UIResponder] {
        var result: [UIResponder] = []
        var seen = Set<ObjectIdentifier>()
        func add(_ r: UIResponder?) {
            guard let r, seen.insert(ObjectIdentifier(r)).inserted else { return }
            result.append(r)
        }
        func walkVC(_ vc: UIViewController) {
            add(vc)
            add(vc.viewIfLoaded)
            for child in vc.children { walkVC(child) }
            if let presented = vc.presentedViewController { walkVC(presented) }
        }
        if let root = window.rootViewController { walkVC(root) }
        for v in allViews(in: window) { add(v); add(v.next) }
        add(window)
        return result
    }

    private func collectToolbarMenus(in nav: UINavigationController) -> [(UIMenu, UIContextMenuInteraction?)] {
        nav.navigationBar.layoutIfNeeded()
        nav.topViewController?.view.layoutIfNeeded()
        var menus: [(UIMenu, UIContextMenuInteraction?)] = []
        var seen = Set<ObjectIdentifier>()
        func add(_ menu: UIMenu?, ctx: UIContextMenuInteraction?) {
            guard let menu, seen.insert(ObjectIdentifier(menu)).inserted else { return }
            menus.append((menu, ctx))
        }
        if let top = nav.topViewController {
            for item in (top.navigationItem.rightBarButtonItems ?? []) + top.navigationItem.trailingItemGroups.flatMap(\.barButtonItems) {
                add(item.menu, ctx: nil)
                if let custom = item.customView {
                    for v in allViews(in: custom) { add((v as? UIButton)?.menu, ctx: (v as? UIControl)?.contextMenuInteraction) }
                }
            }
        }
        for case let control as UIControl in allViews(in: nav.navigationBar) {
            add((control as? UIButton)?.menu, ctx: control.contextMenuInteraction)
            if let ctx = control.contextMenuInteraction,
               let delegate = ctx.delegate,
               !String(describing: type(of: delegate)).contains("EditMenu"),
               let cfg = delegate.contextMenuInteraction(ctx, configurationForMenuAtLocation: CGPoint(x: control.bounds.midX, y: control.bounds.midY)),
               let providerObj = cfg.value(forKey: "actionProvider") {
                typealias ActionProvider = @convention(block) ([UIMenuElement]) -> UIMenu?
                add(unsafeBitCast(providerObj as AnyObject, to: ActionProvider.self)([]), ctx: ctx)
            }
        }
        return menus
    }

    private func invokeToolbarSortAction(systemImage: String, in nav: UINavigationController) async throws {
        let window = try XCTUnwrap(nav.view.window)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var seenActions: [String] = []
        var menuCount = 0
        let presentSel = NSSelectorFromString("_presentMenuAtLocation:")
        while ContinuousClock.now < deadline {
            seenActions.removeAll()
            let responders = allResponders(in: window)
            let menus = collectToolbarMenus(in: nav)
            menuCount = menus.count
            for (menu, ctx) in menus {
                if let ctx, ctx.responds(to: presentSel) {
                    typealias PresentFn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
                    unsafeBitCast(ctx.method(for: presentSel), to: PresentFn.self)(ctx, presentSel, .zero)
                    try? await Task.sleep(for: .milliseconds(120))
                }
                let action = await resolveSortMenuAction(systemImage: systemImage, in: menu, responders: responders, insideSortMenu: false, seen: &seenActions)
                ctx?.dismissMenu()
                if let action {
                    performAction(action)
                    try await Task.sleep(for: .milliseconds(100))
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTFail("Could not find sort UIAction '\(systemImage)' (menus=\(menuCount), seen=\(seenActions))")
    }

    private func resolveSortMenuAction(
        systemImage: String, in menu: UIMenu, responders: [UIResponder], insideSortMenu: Bool, seen: inout [String]
    ) async -> UIAction? {
        let isSortSubmenu = insideSortMenu || menu.title.contains("排序") || menu.title.localizedCaseInsensitiveContains("sort")
        for element in await materializedElements(of: menu, responders: responders, seen: &seen) {
            if let action = element as? UIAction {
                let symbol = action.image?.accessibilityIdentifier ?? ""
                seen.append("\(action.title)[\(symbol)]")
                if isSortSubmenu, (symbol == systemImage || matchesDirectionTitle(action.title, systemImage: systemImage)) { return action }
            } else if let sub = element as? UIMenu {
                seen.append("menu:\(sub.title)(\(sub.children.count))")
                if let hit = await resolveSortMenuAction(systemImage: systemImage, in: sub, responders: responders, insideSortMenu: isSortSubmenu, seen: &seen) { return hit }
            } else {
                seen.append("other:\(type(of: element))")
            }
        }
        return nil
    }

    private func matchesDirectionTitle(_ title: String, systemImage: String) -> Bool {
        systemImage == "arrow.down"
            ? (title == String(localized: "smart_sort_descending") || title.contains("降序") || title.localizedCaseInsensitiveContains("descending"))
            : (title == String(localized: "smart_sort_ascending") || title.contains("升序") || title.localizedCaseInsensitiveContains("ascending"))
    }

    private func materializedElements(of menu: UIMenu, responders: [UIResponder], seen: inout [String]) async -> [UIMenuElement] {
        var output: [UIMenuElement] = []
        let selWithResponder = NSSelectorFromString("_fulfillIfNecessaryWithInitialResponder:")
        let selPlain = NSSelectorFromString("_fulfillIfNecessary")
        let providerBlockSel = NSSelectorFromString("_providerBlock")
        for child in menu.children {
            if let deferred = child as? UIDeferredMenuElement {
                var resolved = (deferred.value(forKey: "fulfilledElements") as? [UIMenuElement]) ?? []
                if resolved.isEmpty, #available(iOS 26.0, *) {
                    for responder in responders where resolved.isEmpty {
                        if let provider = responder.provider(for: deferred), provider.responds(to: providerBlockSel),
                           let blockObj = provider.value(forKey: "_providerBlock") {
                            typealias ProviderBlock = @convention(block) (@escaping ([UIMenuElement]) -> Void) -> Void
                            var items: [UIMenuElement]?
                            unsafeBitCast(blockObj as AnyObject, to: ProviderBlock.self)({ items = $0 })
                            for _ in 0..<15 where items == nil { try? await Task.sleep(for: .milliseconds(10)) }
                            resolved = items ?? []
                        }
                    }
                }
                if resolved.isEmpty, deferred.responds(to: selWithResponder) {
                    for responder in responders where resolved.isEmpty {
                        _ = deferred.perform(selWithResponder, with: responder)
                        resolved = (deferred.value(forKey: "fulfilledElements") as? [UIMenuElement]) ?? []
                    }
                } else if resolved.isEmpty, deferred.responds(to: selPlain) {
                    _ = deferred.perform(selPlain)
                    resolved = (deferred.value(forKey: "fulfilledElements") as? [UIMenuElement]) ?? []
                }
                if resolved.isEmpty { seen.append("unfulfilled:\(type(of: deferred))") }
                for item in resolved {
                    if let nestedDeferred = item as? UIDeferredMenuElement {
                        output.append(contentsOf: await materializedElements(of: UIMenu(children: [nestedDeferred]), responders: responders, seen: &seen))
                    } else {
                        output.append(item)
                    }
                }
            } else {
                output.append(child)
            }
        }
        return output
    }

    private func orderedOCRMatches(of candidates: [String], in window: UIWindow) throws -> [String] {
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let observations = (request.results ?? []).sorted { (1 - $0.boundingBox.midY) < (1 - $1.boundingBox.midY) }
        var matched: [String] = []
        var seen = Set<String>()
        for observation in observations {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            for candidate in candidates where text.contains(candidate) && seen.insert(candidate).inserted {
                matched.append(candidate)
            }
        }
        return matched
    }

    private func waitForOrderedOCR(_ expected: [String], in window: UIWindow, message: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3.5))
        var latest: [String] = []
        while ContinuousClock.now < deadline {
            latest = (try? orderedOCRMatches(of: expected, in: window)) ?? []
            if latest == expected { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertEqual(latest, expected, message)
    }
}

@MainActor @Observable
private final class FolderNavigationProbe {
    var request: SongLibraryLocationRequest?
}

private struct FolderNavigationHarness: View {
    @Bindable var probe: FolderNavigationProbe

    var body: some View {
        NavigationStack { SongListView(locationRequest: $probe.request) }
    }
}
#endif
