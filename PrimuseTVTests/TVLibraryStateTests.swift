#if os(tvOS)
import CryptoKit
import CloudKit
import Foundation
import PrimuseKit
import XCTest
import UIKit
@testable import PrimuseTV

@MainActor
final class TVLibraryStateTests: XCTestCase {
    func testSnapshotDeltaParticipatesInTheInstallBaselineAndSurvivesImport() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let song = fixture.song("delta-song")
        fixture.library.addSongs([song])
        await fixture.library.waitForPendingIndex()
        _ = await fixture.library.persistNowAndWait()
        let sync = LibrarySnapshotSync.shared
        let before = try XCTUnwrap(sync.readTVPayloadInstallBaseline(destinationDirectory: fixture.directory))
        fixture.library.recordPlayback(of: song.id)
        _ = await fixture.library.persistNowAndWait(materializePortableSnapshot: false)
        let after = try XCTUnwrap(sync.readTVPayloadInstallBaseline(destinationDirectory: fixture.directory))
        XCTAssertFalse(SnapshotBaselineGate.isStillValid(captured: before.libraryIdentity, current: after.libraryIdentity))
        let data = try XCTUnwrap(after.existingLibraryData)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["recentPlaybackSongIDs"] as? [String], [song.id])
        XCTAssertTrue(sync.installTVPayload(try fixture.payload(songs: [song]), credentialReference: nil,
                                           destinationDirectory: fixture.directory))
        let reopened = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        XCTAssertEqual(reopened.recentPlaybackSongIDsForSync, [song.id])
    }

    func testCorruptMetadataMergesArtistsAndRefreshesSearchOnImportAndReload() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var good = fixture.song("good")
        good.title = "试航"
        good.artistName = "林测杰"
        good.albumArtistName = "林测杰"
        good.albumTitle = "某张专辑"
        good.filePath = "/音乐/林测杰 - 试航.mp3"
        var damaged = good
        damaged.id = "damaged"
        damaged.title = "测风"
        damaged.filePath = "/音乐/林测杰 - 测风.mp3"
        damaged.artistName = "주꿎쌤"
        damaged.albumArtistName = "주꿎쌤"
        damaged.sourceArtistNames = ["주꿎쌤"]
        damaged.artistPinyin = "obsolete"
        fixture.library.addSongs([good, damaged])
        await fixture.library.waitForPendingIndex()
        XCTAssertEqual(fixture.library.song(id: damaged.id)?.artistName, "林测杰")
        XCTAssertEqual(fixture.library.visibleArtists.map(\.name), ["林测杰"])
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        let results = await store.searchResults("林测杰")
        XCTAssertEqual(Set(results.songs.map { $0.song.id }), [good.id, damaged.id])
        XCTAssertEqual(results.artists.map(\.name), ["林测杰"])
        fixture.library.toggleLiked(songID: damaged.id)
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [good, damaged]), credentialReference: nil,
            destinationDirectory: fixture.directory
        ))
        let imported = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        XCTAssertEqual(imported.song(id: damaged.id)?.artistName, "林测杰")
        XCTAssertEqual(imported.visibleArtists.map(\.name), ["林测杰"])
        XCTAssertEqual(imported.visibleAlbums.count, 1)
        XCTAssertTrue(imported.isLiked(songID: damaged.id))
        XCTAssertNil(imported.song(id: damaged.id)?.artistPinyin)
        _ = await imported.persistNowAndWait()
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertEqual(restarted.song(id: damaged.id)?.artistName, "林测杰")
        XCTAssertTrue(restarted.isLiked(songID: damaged.id))
    }

    @MainActor
    private final class RecoveryProbe {
        var unavailable = true
    }
    private struct EmptyDirectoryLister: TVDirectoryLister {
        func list(_ path: String) async throws -> [TVDirEntry] { [] }
    }

    private struct TwoFactorResolver: StreamResolver {
        let token: String?

        func loginForDeviceToken(source: MusicSource, credential: SourceCredential?, otp: String) async throws -> String? {
            token
        }

        func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
            guard let token, source.deviceId == token else { throw StreamResolveError.needs2FA }
            return URL(string: "https://nas.example/" + song.id)!
        }
    }

    private actor CommitGate {
        private(set) var entered = false
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            entered = true
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private actor PausedDirectoryLister: TVDirectoryLister {
        private(set) var reachedChild = false

        func list(_ path: String) async throws -> [TVDirEntry] {
            if path == "/" {
                return (0..<25).map {
                    TVDirEntry(name: "song-\($0).mp3", isDir: false, size: 1_000,
                               path: "/song-\($0).mp3")
                } + [TVDirEntry(name: "child", isDir: true, size: 0, path: "/child")]
            }
            reachedChild = true
            try await Task.sleep(for: .seconds(30))
            return []
        }
    }

    @MainActor
    struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let defaultsName: String
        let sources: SourcesStore
        let library: MusicLibrary
        let source: MusicSource

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("TVLibraryStateTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaultsName = "TVLibraryStateTests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: defaultsName)!
            sources = SourcesStore(storageDirectoryURL: directory)
            library = MusicLibrary(storageDirectory: directory)
            source = MusicSource(id: UUID().uuidString, name: "Fixture", type: .local)
            try sources.addDurably(source)
        }

        func song(_ id: String) -> Song {
            Song(id: id, title: "Track \(id)", fileFormat: .mp3,
                 filePath: "/Music/\(id).mp3", sourceID: source.id)
        }

        func store(podcastStore: PodcastStore? = nil,
                   scanPersistence: @escaping @MainActor @Sendable (MusicLibrary) async -> Result<Void, AppleTVTransferFailure> = {
            await $0.persistNowAndWait()
        }) -> TVStore {
            TVStore(sourcesStore: sources, library: library, defaults: defaults,
                    podcastStore: podcastStore,
                    sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                    scanPersistence: scanPersistence)
        }

        func payload(songs: [Song], sources: [MusicSource]? = nil) throws -> LANSyncPayload {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let rows = try JSONSerialization.jsonObject(with: encoder.encode(songs))
            let snapshot = try JSONSerialization.data(withJSONObject: ["songs": rows, "playlists": []])
            return LANSyncPayload(
                libraryGz: LibrarySnapshotSync.gzip(snapshot),
                sourcesGz: LibrarySnapshotSync.gzip(try encoder.encode(sources ?? [source])),
                credentials: CredentialBundle()
            )
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: defaultsName)
            // SQLite handles can outlive the test's lexical scope because
            // derived-cache writes are asynchronous; let the sandbox reap tmp.
        }
    }

    private func artworkStore(_ fixture: Fixture, name: String) -> MetadataAssetStore {
        MetadataAssetStore(storageDirectory: fixture.directory.appendingPathComponent(name))
    }

    private func artworkSnapshot(_ songs: [Song]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONSerialization.data(withJSONObject: [
            "songs": JSONSerialization.jsonObject(with: encoder.encode(songs)),
            "playlists": []
        ])
    }

    private func artworkImage() throws -> Data {
        try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.pngData())
    }

    func testPortableArtworkRestoresSongAlbumAndArtistCoversWithContentDeduplication() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let sender = artworkStore(fixture, name: "sender")
        let receiver = artworkStore(fixture, name: "receiver")
        var first = fixture.song("first")
        first.albumID = "album"
        first.artistName = "Artwork Artist"
        first.artistArtworkFileName = "/artists/portrait.jpg"
        var second = fixture.song("second")
        second.albumID = "album"
        second.artistName = first.artistName
        let original = try artworkImage()
        sender.storeCoverSync(original, for: first.id)
        sender.storeCoverSync(original, for: second.id)
        _ = await sender.storeAlbumCover(original, forAlbumID: "album")
        let artist = try XCTUnwrap(MusicLibrary.computeAlbumsAndArtists(songs: [first, second]).artists.first)
        let thumbnail = try XCTUnwrap(artist.thumbnailPath)
        let sourceCacheID = artist.id + "\u{1F}" + thumbnail
        _ = await sender.storeArtistImage(original, forArtistID: artist.id)
        _ = await sender.storeArtistImage(original, forArtistID: sourceCacheID)
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try artworkSnapshot([first, second]), assetStore: sender
        )
        let transfer = try XCTUnwrap(prepared)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: transfer.data) as? [String: Any])
        XCTAssertEqual((object["cachedArtworkAssets"] as? [String: String])?.count, 1)
        XCTAssertEqual((object["artworkCacheReferences"] as? [String: String])?.count, 5)
        MusicLibrary.restorePortableArtworkAssets(from: transfer.data, assetStore: receiver)
        let firstCover = try XCTUnwrap(receiver.readCoverData(named: receiver.expectedCoverFileName(for: first.id)))
        XCTAssertNotNil(UIImage(data: firstCover))
        XCTAssertEqual(firstCover, receiver.readCoverData(named: receiver.expectedCoverFileName(for: second.id)))
        let albumCover = await receiver.cachedAlbumCover(forAlbumID: "album")
        XCTAssertEqual(firstCover, albumCover)
        let artistCover = await receiver.cachedArtistImage(forArtistID: artist.id)
        let sourceArtistCover = await receiver.cachedArtistImage(forArtistID: sourceCacheID)
        XCTAssertEqual(firstCover, artistCover)
        XCTAssertEqual(firstCover, sourceArtistCover)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: receiver.customArtworkDirectoryURL.path).isEmpty)
    }

    func testPortableArtworkFiltersDeviceLocalCoversBeforeCloudExport() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let sender = artworkStore(fixture, name: "sender")
        var local = fixture.song("local-only")
        local.artistName = "Local Artist"
        let remoteSource = MusicSource(id: "remote", name: "Remote", type: .smb)
        var remote = fixture.song("remote-song")
        remote.sourceID = remoteSource.id
        sender.storeCoverSync(try artworkImage(), for: local.id)
        let localArtist = try XCTUnwrap(MusicLibrary.computeAlbumsAndArtists(songs: [local]).artists.first)
        _ = await sender.storeArtistImage(try artworkImage(), forArtistID: localArtist.id)
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try artworkSnapshot([local, remote]), cloudSources: [fixture.source, remoteSource], assetStore: sender
        )
        let transfer = try XCTUnwrap(prepared)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: transfer.data) as? [String: Any])
        XCTAssertEqual((object["songs"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [remote.id])
        XCTAssertNil(object["cachedArtworkAssets"])
        XCTAssertNil(object["artworkCacheReferences"])
    }

    func testPortableArtworkBudgetDoesNotDiscardLibraryMetadata() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let sender = artworkStore(fixture, name: "sender")
        let song = fixture.song("budget")
        sender.storeCoverSync(try artworkImage(), for: song.id)
        let prepared = await MusicLibrary.preparePortableSnapshotDataIncludingArtworkAssets(
            try artworkSnapshot([song]), assetStore: sender, maximumArtworkBytes: 0
        )
        let transfer = try XCTUnwrap(prepared)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: transfer.data) as? [String: Any])
        XCTAssertEqual((object["songs"] as? [[String: Any]])?.count, 1)
        XCTAssertNil(object["cachedArtworkAssets"])
        XCTAssertLessThan(transfer.data.count, 60 * 1024 * 1024)
    }

    func testPortableArtworkRejectsCorruptContentAndUnrelatedReferences() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let receiver = artworkStore(fixture, name: "receiver")
        let song = fixture.song("valid")
        let data = try artworkImage()
        let contentID = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: artworkSnapshot([song])) as? [String: Any])
        let name = receiver.expectedCoverFileName(for: song.id)
        let otherName = receiver.expectedCoverFileName(for: "unrelated")
        snapshot["artworkCacheReferences"] = [name: contentID, otherName: contentID, "../escape.jpg": contentID, "artist/" + otherName: contentID, "artist/../" + name: contentID]
        snapshot["cachedArtworkAssets"] = [contentID: Data("invalid".utf8).base64EncodedString()]
        MusicLibrary.restorePortableArtworkAssets(from: try JSONSerialization.data(withJSONObject: snapshot), assetStore: receiver)
        XCTAssertNil(receiver.readCoverData(named: name))
        snapshot["cachedArtworkAssets"] = [contentID: data.base64EncodedString()]
        MusicLibrary.restorePortableArtworkAssets(from: try JSONSerialization.data(withJSONObject: snapshot), assetStore: receiver)
        XCTAssertEqual(receiver.readCoverData(named: name), data)
        XCTAssertNil(receiver.readCoverData(named: otherName))
        XCTAssertNil(receiver.readCoverData(named: "artist/" + otherName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiver.artworkDirectoryURL.deletingLastPathComponent().appendingPathComponent("escape.jpg").path))
    }

    func testAlbumArtworkPrefersSongWithSourceCoverReference() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var withoutCover = fixture.song("first-track")
        withoutCover.albumTitle = "Artwork Album"
        withoutCover.artistName = "Artwork Artist"
        var withCover = fixture.song("source-cover")
        withCover.albumTitle = "Artwork Album"
        withCover.artistName = "Artwork Artist"
        withCover.coverArtFileName = "https://example.com/album.jpg"
        fixture.library.addSongs([withoutCover, withCover])
        await fixture.library.waitForPendingIndex()
        let albumID = try XCTUnwrap(fixture.library.song(id: withCover.id)?.albumID)
        XCTAssertEqual(fixture.library.preferredArtworkSong(forAlbumID: albumID)?.id, withCover.id)
    }

    func testYearWallRefreshesWhenAlbumIndexFinishesAfterSongBackfill() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var track = fixture.song("year-wall")
        track.artistName = "Artist"
        track.albumTitle = "Album"
        fixture.library.addSongs([track])
        await fixture.library.waitForPendingIndex()
        track.year = 1986
        fixture.library.replaceSongs([track], maintenance: .deferred)
        await fixture.library.waitForCatalogMirror() // 年份墙读目录:等改动落进目录(界面上由专辑版本号变化再准备一次)
        let store = fixture.store()
        await store.prepareAlbumBrowseLayout(.year)
        XCTAssertEqual(store.albumBrowseLayout(.year)?.items.first?.year, 1986)
        await fixture.library.waitForPendingIndex()
        XCTAssertEqual(fixture.library.visibleAlbums.first?.year, 1986)
        await store.prepareAlbumBrowseLayout(.year)
        XCTAssertEqual(store.albumBrowseLayout(.year)?.items.first?.year, 1986)
        XCTAssertEqual(store.albumBrowseLayout(.year)?.sections.first?.bucket, "decade-1980")
    }

    func testCollectionPlaybackStartsSelectedSongAndKeepsCollectionQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("first"), fixture.song("second"), fixture.song("outside")])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload()
        XCTAssertTrue(store.playResolvedQueue(songIDs: ["first", "second"], shuffled: false, startingAt: "second"))
        XCTAssertEqual(store.nowPlaying.songID, "second")
        store.previous(restartCurrentIfNeeded: false)
        XCTAssertEqual(store.nowPlaying.songID, "first")
        store.next()
        XCTAssertEqual(store.nowPlaying.songID, "second")
        store.engine.stop()
    }

    func testFinishScanPruningRemovesDeletedSongsFromTVQueueAndClearsWhenEmpty() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let first = fixture.song("first")
        let second = fixture.song("second")
        let third = fixture.song("third")
        fixture.library.addSongs([first, second, third])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload()
        XCTAssertTrue(store.playResolvedQueue(songIDs: ["first", "second", "third"], shuffled: false, startingAt: "first"))
        XCTAssertEqual(store.nowPlaying.songID, "first")

        let partialPrune = try await fixture.library.beginScanPruning(keeping: [third.id], sourceID: fixture.source.id, removing: 2)
        fixture.library.finishScanPruning(partialPrune)
        XCTAssertEqual(store.nowPlaying.songID, "third")
        XCTAssertTrue(store.queueUpNextIDs.isEmpty)

        let fullPrune = try await fixture.library.beginScanPruning(keeping: [], sourceID: fixture.source.id, removing: 1)
        fixture.library.finishScanPruning(fullPrune)
        XCTAssertFalse(store.hasNowPlaying)
        XCTAssertTrue(store.nowPlaying.songID.isEmpty)
        XCTAssertTrue(store.queueUpNextIDs.isEmpty)
        store.engine.stop()
    }

    func testSearchListsEveryMatchingAlbumIncludingCompilationsByTrackArtist() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var songs = (1...13).map { index -> Song in
            var song = fixture.song("solo-\(index)")
            song.title = "Song \(index)"
            song.artistName = "Lin"
            song.albumArtistName = "Lin"
            song.albumTitle = "Album \(index)"
            song.filePath = "/Music/Album \(index)/01.mp3"
            return song
        }
        // 只有这一首署了这位歌手的合辑:艺人页里有它,搜索结果里也要有。
        var duet = fixture.song("compilation-duet")
        duet.title = "Duet"
        duet.artistName = "Lin"
        duet.albumArtistName = "Harbor Records"
        duet.albumTitle = "Summer Mix"
        duet.filePath = "/Music/Summer Mix/07.mp3"
        songs.append(duet)
        fixture.library.addSongs(songs)
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload()

        let results = await store.searchResults("Lin")
        XCTAssertEqual(results.albums.count, 14)
        XCTAssertEqual(Set(results.albums.map(\.title)),
                       Set((1...13).map { "Album \($0)" } + ["Summer Mix"]))
        // 专辑名、专辑艺人直接对上的排在前面,靠歌补上的合辑在最后。
        XCTAssertEqual(results.albums.last?.title, "Summer Mix")
    }

    func testSearchMatchesTheProviderPathAndPreservesLocalFilesInSongsDirectory() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let server = MusicSource(id: "server", name: "Server", type: .navidrome)
        try fixture.sources.addDurably(server)
        let sharedPath = "/songs/文件标记.mp3"
        var remote = Song(id: "remote", title: "Track A", fileFormat: .mp3, filePath: sharedPath,
                          sourceID: server.id, serverFilePath: "录音室/旧目录/01.mp3")
        let local = Song(id: "local", title: "Track B", fileFormat: .mp3, filePath: sharedPath,
                         sourceID: fixture.source.id)
        fixture.library.addSongs([remote, local])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)

        let old = await store.searchResults("文件标记", relatedConcepts: ["旧目录"])
        XCTAssertEqual(old.songs.map { $0.song.id }, [local.id, remote.id])
        XCTAssertEqual(old.songs.map { $0.song.displayPath }, [sharedPath, remote.serverFilePath])
        XCTAssertEqual(old.songs.last?.relatedConcept, "旧目录")
        XCTAssertEqual(store.searchHits("文件标记").songs.map { $0.song.id }, [local.id])

        remote.serverFilePath = "录音室/新目录/01.mp3"
        fixture.library.replaceSong(remote)
        await fixture.library.waitForPendingIndex()
        XCTAssertNotEqual(old.libraryRevision, fixture.library.searchRevision)
        let fresh = await store.searchResults("文件标记", relatedConcepts: old.relatedConcepts)
        XCTAssertEqual(fresh.songs.map { $0.song.id }, [local.id])
        let moved = await store.searchResults("新目录")
        XCTAssertEqual(moved.songs.first?.song.displayPath, remote.serverFilePath)
    }

    func testPreviousTrackShortcutSkipsEvenAfterPlaybackHasAdvanced() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("first"), fixture.song("second")])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload()
        let first = try XCTUnwrap(store.song("first"))
        let second = try XCTUnwrap(store.song("second"))
        // 显式给出列表顺序: 两首歌的加入时间几乎相同, 整库可见顺序时先时后。
        XCTAssertTrue(store.play(second, in: [first.id, second.id]))
        store.engine.prepareForSelection(startAt: 20)
        XCTAssertEqual(store.currentTime, 20)
        store.previous(restartCurrentIfNeeded: false)
        XCTAssertEqual(store.nowPlaying.songID, first.id)
        store.engine.stop()
    }

    func testSpokenWordFolderTagKeepsBooksOutOfMusicAndShuffle() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var chapter = fixture.song("tagged-book-chapter")
        chapter.filePath = "/Audiobooks/Novel/01.mp3"
        let track = fixture.song("untagged-music-track")
        fixture.library.addSongs([chapter, track])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        let spokenWord = SpokenWordStore.shared
        spokenWord.setSpokenWordFolder(true, sourceID: fixture.source.id, path: "/Audiobooks")
        defer { spokenWord.setSpokenWordFolder(false, sourceID: fixture.source.id, path: "/Audiobooks") }
        // 标签 600ms 去抖后通知重分;分流变了而可见顺序没变,音乐列表也要跟着重建。
        let deadline = Date().addingTimeInterval(8)
        while store.songs.contains(where: { $0.id == chapter.id }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(fixture.library.spokenWordSongIDs.contains(chapter.id))
        XCTAssertFalse(store.songs.contains { $0.id == chapter.id })
        XCTAssertTrue(store.songs.contains { $0.id == track.id })
        let ids = await store.wholeLibraryPlaybackIDs()
        XCTAssertTrue(store.playResolvedQueue(songIDs: try XCTUnwrap(ids), shuffled: true, alreadyVisible: true))
        XCTAssertEqual(store.nowPlaying.songID, track.id)
        XCTAssertFalse(store.queueUpNextIDs.contains(chapter.id))
        store.engine.stop()
    }

    func testLibraryPodcastPlaysWithEpisodeTitleAndShowNameWithoutSubscriptions() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = MusicSource(name: "Fixture ABS", type: .audiobookshelf)
        try fixture.sources.addDurably(source)
        let store = fixture.store()
        var episode = fixture.song("episode-a-" + source.id)
        episode.sourceID = source.id
        episode.filePath = AudiobookshelfAPIProtocol.trackPath(itemID: "show", kind: .episode(id: "a"), fileExtension: "mp3")
        episode.genre = "Technology"
        episode.albumTitle = "Fixture Show"
        episode.artistName = "Fixture Host"
        var next = episode
        next.id = "episode-b-" + source.id
        next.title = "Next Episode"
        next.filePath = AudiobookshelfAPIProtocol.trackPath(itemID: "show", kind: .episode(id: "b"), fileExtension: "mp3")
        var chapter = fixture.song("book-" + source.id)
        chapter.sourceID = source.id
        chapter.filePath = AudiobookshelfAPIProtocol.trackPath(itemID: "book", kind: .file(ino: "1"), fileExtension: "mp3")
        chapter.albumTitle = "Fixture Book"
        fixture.library.addSongs([episode, next, chapter])
        await fixture.library.waitForPendingIndex()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        XCTAssertEqual(Set(fixture.library.localPodcastSongs.map(\.id)), [episode.id, next.id])
        XCTAssertEqual(fixture.library.spokenWordSongs.map(\.id), [chapter.id])
        XCTAssertTrue(store.playSpokenWordBook(songIDs: [episode.id, next.id], startingAt: episode.id))
        defer { store.engine.stop() }
        XCTAssertTrue(store.currentItemIsPodcast)
        XCTAssertEqual(TVSpokenWordText.bookTitle(store), episode.title)
        XCTAssertEqual(TVSpokenWordText.author(store), "Fixture Show")
        XCTAssertNil(TVSpokenWordText.partTitle(store))
        XCTAssertEqual(store.queueUpNextIDs, [next.id])
        store.playQueueItem(at: 0)
        XCTAssertEqual(TVSpokenWordText.bookTitle(store), next.title)
    }

    func testTopShelfBookLinkResumesSavedChapterWithoutMusic() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let chapters = (1...3).map { number in
            var chapter = fixture.song("top-shelf-\(fixture.source.id)-\(number)")
            chapter.genre = "Audiobook"
            chapter.albumTitle = "Top Shelf Book"
            chapter.trackNumber = number
            chapter.duration = 600
            return chapter
        }
        fixture.library.addSongs(chapters)
        await fixture.library.waitForPendingIndex()
        let progress = SpokenWordStore.shared
        progress.rememberPosition(120, duration: 600, forSongID: chapters[1].id)
        defer { chapters.forEach { progress.clearPosition(forSongID: $0.id) } }
        let bookID = try XCTUnwrap(fixture.library.spokenWordBookIDs[chapters[0].id])
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        XCTAssertTrue(store.songs.isEmpty)
        var link = URLComponents()
        link.scheme = "primuse"
        link.host = "book"
        link.queryItems = [URLQueryItem(name: "id", value: bookID)]
        store.handleDeepLink(try XCTUnwrap(link.url))
        XCTAssertEqual(store.nowPlaying.songID, chapters[1].id)
        XCTAssertEqual(store.queueUpNextIDs, [chapters[2].id])
        store.engine.stop()
    }

    func testUnavailableTopShelfBookLinkIsConsumedAfterInitialSync() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        store.handleDeepLink(try XCTUnwrap(URL(string: "primuse://book?id=missing-book")))
        store.finishPendingRadioDeepLink()
        guard case .failed(let message) = store.playbackIssue else {
            return XCTFail("A missing book should report that it is unavailable")
        }
        XCTAssertEqual(message, String(localized: "spoken_word_book_unavailable", bundle: Bundle(for: TVStore.self)))
        store.playbackIssue = nil
        store.flushPendingDeepLink(isFinalAttempt: true)
        XCTAssertNil(store.playbackIssue)
    }

    private func makeTopShelfPodcasts(_ fixture: Fixture) throws -> (PodcastStore, [PodcastEpisode]) {
        let directory = fixture.directory.appendingPathComponent("Podcasts", isDirectory: true)
        let episodesDirectory = directory.appendingPathComponent("Episodes", isDirectory: true)
        try FileManager.default.createDirectory(at: episodesDirectory, withIntermediateDirectories: true)
        let showID = "top-shelf-show-" + fixture.source.id
        let show = PodcastShow(id: showID, feedURL: URL(fileURLWithPath: "/missing-podcast-feed.xml"),
                               title: "Podcast", directoryID: 1, subscribedAt: Date())
        let episodes: [PodcastEpisode] = (0..<3).map { (index: Int) -> PodcastEpisode in
            let guid = String(index)
            let published = Date(timeIntervalSince1970: Double(3 - index))
            let duration: TimeInterval? = index == 0 ? nil : 600
            let enclosure = URL(fileURLWithPath: "/missing-podcast-\(index).mp3")
            return PodcastEpisode(id: PodcastIdentity.episodeID(showID: showID, guid: guid),
                                  showID: showID, guid: guid, title: "Episode \(index)",
                                  publishedAt: published, duration: duration,
                                  enclosureURL: enclosure, firstSeenAt: Date())
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(["shows": [show]]).write(to: directory.appendingPathComponent("shows.json"))
        try encoder.encode(episodes).write(to: episodesDirectory.appendingPathComponent(PodcastIdentity.digest(showID) + ".json"))
        let checks = [showID: PodcastRegionGate.Check(
            country: PodcastAvailabilityService.shared.policy.directoryCountry, available: true, checkedAt: Date()
        )]
        fixture.defaults.set(try JSONEncoder().encode(checks), forKey: "primuse.podcast.regionChecks.v1")
        return (PodcastStore(defaults: fixture.defaults, directory: directory), episodes)
    }

    private func waitForPodcasts(_ podcasts: PodcastStore) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !podcasts.isLoaded, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(podcasts.isLoaded)
    }

    func testTopShelfPodcastLinkWaitsForLoadAndResumesWithoutMusic() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, episodes) = try makeTopShelfPodcasts(fixture)
        let episode = episodes[0]
        let progress = SpokenWordStore.shared
        progress.rememberPosition(120, duration: 600, forSongID: episode.id)
        defer { progress.clearPosition(forSongID: episode.id) }
        let store = fixture.store(podcastStore: podcasts)
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        store.handleDeepLink(try XCTUnwrap(URL(string: "primuse://podcast?id=\(episode.id)")))
        XCTAssertFalse(podcasts.isLoaded)
        XCTAssertNil(store.currentPodcastEpisodeID)
        await Task.yield()
        try await waitForPodcasts(podcasts)
        XCTAssertEqual(store.currentPodcastEpisodeID, episode.id)
        XCTAssertEqual(store.nowPlaying.title, episode.title)
        XCTAssertGreaterThan(store.currentTime, 0)
        XCTAssertLessThanOrEqual(store.currentTime, 120)
        XCTAssertTrue(store.songs.isEmpty)
        let draft = try XCTUnwrap(store.topShelfPodcastDrafts().first)
        XCTAssertEqual(draft.id, episode.id)
        XCTAssertEqual(try XCTUnwrap(draft.playbackProgress), 0.2, accuracy: 0.001)
        store.engine.stop()
    }

    func testTopShelfPodcastsExcludeFinishedEpisodesAndPreserveProgress() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, episodes) = try makeTopShelfPodcasts(fixture)
        podcasts.loadIfNeeded()
        try await waitForPodcasts(podcasts)
        let progress = SpokenWordStore.shared
        episodes.forEach { progress.rememberPosition(180, duration: 600, forSongID: $0.id) }
        progress.markFinished(true, songIDs: [episodes[1].id])
        defer {
            progress.markFinished(false, songIDs: [episodes[1].id])
            episodes.forEach { progress.clearPosition(forSongID: $0.id) }
        }
        let store = fixture.store(podcastStore: podcasts)
        let drafts = store.topShelfPodcastDrafts()
        XCTAssertEqual(drafts.map(\.id), [episodes[2].id, episodes[0].id])
        XCTAssertEqual(drafts.compactMap(\.playbackProgress), [0.3, 0.3])
        let link = try XCTUnwrap(URLComponents(string: drafts[0].playURL))
        XCTAssertEqual(link.host, "podcast")
        XCTAssertEqual(link.queryItems?.first { $0.name == "show" }?.value, episodes[2].showID)
    }

    func testTopShelfMixesRSSAndAudiobookshelfByListeningTimeAndResumesTheLibraryEpisode() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, rss) = try makeTopShelfPodcasts(fixture)
        podcasts.loadIfNeeded()
        try await waitForPodcasts(podcasts)
        let source = MusicSource(name: "Fixture ABS", type: .audiobookshelf)
        try fixture.sources.addDurably(source)
        let store = fixture.store(podcastStore: podcasts)
        let episodes: [Song] = (1...3).map { index in
            Song(id: source.id + "-\(index)", title: "Episode \(index)", albumTitle: "Fixture Show",
                 trackNumber: index, duration: 600, fileFormat: .mp3,
                 filePath: AudiobookshelfAPIProtocol.trackPath(itemID: "show", kind: .episode(id: "\(index)"), fileExtension: "mp3"),
                 sourceID: source.id, dateAdded: Date(timeIntervalSince1970: Double(index)), coverArtFileName: "fixture-cover")
        }
        fixture.library.addSongs(episodes)
        await fixture.library.waitForPendingIndex()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        let progress = SpokenWordStore.shared
        let time = Date().addingTimeInterval(-60)
        for (id, offset) in [(rss[0].id, 30.0), (episodes[0].id, 20.0), (rss[1].id, 10.0)] {
            XCTAssertTrue(progress.adoptServerProgress(songID: id, position: 150, duration: 600, isFinished: false,
                                                      updatedAt: time.addingTimeInterval(offset)))
        }
        progress.markFinished(true, songIDs: [episodes[2].id])
        defer {
            progress.markFinished(false, songIDs: [episodes[2].id])
            for id in [rss[0].id, rss[1].id, episodes[0].id] { progress.clearPosition(forSongID: id) }
            store.engine.stop()
        }

        let drafts = store.topShelfPodcastDrafts()
        XCTAssertEqual(drafts.map(\.id), [rss[0].id, episodes[0].id, rss[1].id])
        let episode = try XCTUnwrap(drafts.first { $0.id == episodes[0].id })
        let showID = try XCTUnwrap(fixture.library.localPodcastShowID(forSongID: episode.id))
        progress.setArchived(true, bookIDs: [showID])
        XCTAssertEqual(store.topShelfPodcastDrafts().map(\.id), [rss[0].id, rss[1].id])
        progress.setArchived(false, bookIDs: [showID])
        XCTAssertEqual(episode.showTitle, "Fixture Show")
        XCTAssertEqual(try XCTUnwrap(episode.playbackProgress), 0.25, accuracy: 0.001)
        guard case .library(let artworkSource, let reference) = episode.artwork else { return XCTFail("Expected library artwork") }
        XCTAssertEqual(artworkSource?.id, source.id)
        XCTAssertEqual(reference, "fixture-cover")
        XCTAssertTrue(store.songs.isEmpty)
        store.handleDeepLink(try XCTUnwrap(URL(string: episode.playURL)))
        XCTAssertNil(store.currentPodcastEpisodeID)
        XCTAssertEqual(store.currentSongID, episodes[0].id)
        XCTAssertEqual(store.queueUpNextIDs, [episodes[1].id])
        XCTAssertGreaterThan(store.currentTime, 0)
        XCTAssertLessThanOrEqual(store.currentTime, 150)
    }

    func testUnavailableTopShelfPodcastLinkIsConsumedAfterLoad() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, _) = try makeTopShelfPodcasts(fixture)
        let store = fixture.store(podcastStore: podcasts)
        store.handleDeepLink(try XCTUnwrap(URL(string: "primuse://podcast?id=missing")))
        store.finishPendingRadioDeepLink()
        try await waitForPodcasts(podcasts)
        guard case .failed(let message) = store.playbackIssue else {
            return XCTFail("A missing episode should report that it is unavailable after loading")
        }
        XCTAssertEqual(message, String(localized: "podcast_episode_missing", bundle: Bundle(for: TVStore.self)))
        store.playbackIssue = nil
        store.flushPendingDeepLink(isFinalAttempt: true)
        XCTAssertNil(store.playbackIssue)
    }

    func testPendingPodcastLinkDoesNotReplaceANewerListeningChoice() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, episodes) = try makeTopShelfPodcasts(fixture)
        let store = fixture.store(podcastStore: podcasts)
        store.handleDeepLink(try XCTUnwrap(URL(string: "primuse://podcast?id=\(episodes[0].id)")))
        store.playPodcast(episodes[1])
        try await waitForPodcasts(podcasts)
        store.flushPendingDeepLink(isFinalAttempt: true)
        XCTAssertEqual(store.currentPodcastEpisodeID, episodes[1].id)
        store.engine.stop()
    }

    func testMissingCachedPodcastReportsRefreshFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (podcasts, episodes) = try makeTopShelfPodcasts(fixture)
        podcasts.loadIfNeeded()
        try await waitForPodcasts(podcasts)
        let store = fixture.store(podcastStore: podcasts)
        let showID = episodes[0].showID
        store.handleDeepLink(try XCTUnwrap(URL(string: "primuse://podcast?id=missing&show=\(showID)")))
        let deadline = Date().addingTimeInterval(3)
        while store.playbackIssue == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let failure = try XCTUnwrap(podcasts.refreshFailures[showID])
        guard case .failed(let message) = store.playbackIssue else {
            return XCTFail("A failed feed refresh should report its error")
        }
        XCTAssertEqual(message, failure)
        store.playbackIssue = nil
        store.flushPendingDeepLink(isFinalAttempt: true)
        XCTAssertNil(store.playbackIssue)
    }

    func testLikesSurviveLibraryRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("liked")])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        store.toggleLiked("liked")
        _ = await fixture.library.persistNowAndWait()

        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertTrue(restarted.isLiked(songID: "liked"))
        XCTAssertTrue(store.normalPlaylists.contains { $0.kind == .liked && $0.count == 1 })
    }

    func testChoosingAnotherLineKeepsScannedSongsAndDirectories() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routeID = UUID()
        let scannedAt = Date(timeIntervalSince1970: 1_789_000_000)
        try fixture.sources.updateLocalDurably(fixture.source.id) { source in
            source.type = .webdav
            source.connectionConfiguration = .init(
                publicEndpoint: .init(host: "first.example", port: 443, useSsl: true, pathPrefix: "/dav"),
                additionalEndpoints: [
                    .init(id: routeID, endpoint: .init(host: "second.example", port: 8443, useSsl: true, pathPrefix: "/proxy/dav"))
                ]
            )
            source = source.projectingPreferredConnectionForLegacy()
            source.songCount = 1
            source.lastScannedAt = scannedAt
            source.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: .webdav)
        }
        let song = fixture.song("saved-track")
        fixture.library.addSongs([song])
        let store = fixture.store()
        var source = try XCTUnwrap(fixture.sources.source(id: fixture.source.id))
        source.connectionConfiguration?.selectedRoute = .alternative(routeID)
        source = source.projectingPreferredConnectionForLegacy()
        XCTAssertTrue(store.updateSource(source, password: nil))
        let saved = try XCTUnwrap(fixture.sources.source(id: source.id))
        XCTAssertEqual(saved.host, "second.example")
        XCTAssertEqual(saved.songCount, 1)
        XCTAssertEqual(saved.lastScannedAt, scannedAt)
        XCTAssertEqual(saved.scannedDirectories, ["/Music"])
        XCTAssertNotNil(fixture.library.song(id: song.id))
    }

    func testRemovingFirstAddressKeepsCatalogWhenAnExistingRouteBecomesPrimary() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let remaining = SourceConnectionEndpoint(host: "west.example", port: 8443, useSsl: true, pathPrefix: "/dav")
        try fixture.sources.updateLocalDurably(fixture.source.id) { source in
            source.type = .webdav
            source.connectionConfiguration = .init(
                publicEndpoint: .init(host: "east.example", port: 443, useSsl: true, pathPrefix: "/dav"),
                additionalEndpoints: [.init(endpoint: remaining)]
            )
            source = source.projectingPreferredConnectionForLegacy()
        }
        let song = fixture.song("existing")
        fixture.library.addSongs([song])
        let store = fixture.store()
        var edited = try XCTUnwrap(fixture.sources.source(id: fixture.source.id))
        edited.connectionConfiguration = .init(publicEndpoint: remaining)
        XCTAssertTrue(store.updateSource(edited.projectingPreferredConnectionForLegacy(), password: nil))
        XCTAssertNotNil(fixture.library.song(id: song.id))
    }

    func testLocalSourceRemovalRetainsSharedRecordAndRestoresSongs() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("kept")])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        store.deleteSource(fixture.source.id)

        XCTAssertEqual(fixture.sources.source(id: fixture.source.id)?.isDeleted, false)
        XCTAssertNotNil(fixture.library.song(id: "kept"))
        XCTAssertNil(store.song("kept"))
        // 重启会重新读取曲库,旧实例的显隐观察者不应参与新实例的恢复。
        let restartedLibrary = MusicLibrary(storageDirectory: fixture.directory)
        let restarted = TVStore(
            sourcesStore: SourcesStore(storageDirectoryURL: fixture.directory),
            library: restartedLibrary,
            defaults: fixture.defaults,
            sessionStore: PlaybackSessionStore(url: fixture.directory.appendingPathComponent("session.json"))
        )
        restarted.reload()
        XCTAssertFalse(restarted.sources.contains { $0.id == fixture.source.id })
        restarted.restoreSource(fixture.source.id)
        await restartedLibrary.waitForPendingIndex()
        XCTAssertNotNil(restarted.song("kept"))
    }

    func testNormalReloadKeepsCanonicalIncrementalSongs() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old")])
        _ = await fixture.library.persistNowAndWait()
        fixture.library.addSongs([fixture.song("new")], pruneMissingSongs: false)
        _ = await fixture.library.persistIncrementalNowAndWait()

        let store = fixture.store()
        store.reload()
        XCTAssertEqual(Set(store.songs.map(\.id)), ["old", "new"])
    }

    func testPublishedIndexRefreshesTVWithoutManualReload() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        fixture.library.addSongs([fixture.song("first")], pruneMissingSongs: false)
        await fixture.library.waitForPendingIndex()
        for _ in 0..<100 where store.song("first") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.song("first"))

        fixture.library.addSongs([fixture.song("second")], pruneMissingSongs: false)
        await fixture.library.waitForPendingIndex()
        for _ in 0..<100 where store.song("second") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(store.songs.map(\.id)), ["first", "second"])
        _ = await fixture.library.persistNowAndWait()
    }

    func testPlaybackRecordAppearsInTVRecentlyPlayedInNewestOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let songs = [fixture.song("first"), fixture.song("second")]
        fixture.library.addSongs(songs, pruneMissingSongs: false)
        await fixture.library.waitForPendingIndex()
        for _ in 0..<100 where store.song("first") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.song("first"))

        let historyChange = expectation(description: "TV observes recent playback change")
        withObservationTracking {
            _ = store.recentlyPlayed.map(\.id)
        } onChange: {
            historyChange.fulfill()
        }

        fixture.library.recordPlayback(of: "first")
        fixture.library.recordPlayback(of: "second")

        await fulfillment(of: [historyChange], timeout: 1)
        XCTAssertEqual(fixture.library.recentlyPlayedSongs(limit: 2).map(\.id), ["second", "first"])
        XCTAssertEqual(store.recentlyPlayed.map(\.id), ["second", "first"])
    }

    func testSyntheticOwnedWAVPlaybackRecordsRecentlyPlayed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = MusicSource(
            id: TVLocalTransferSource.sourceID,
            name: "Synthetic playback",
            type: .local,
            basePath: TVLocalTransferSource.root.path,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        )
        try fixture.sources.addDurably(source)
        let fileName = "TVLibraryStateTests-\(UUID().uuidString).wav"
        let fileURL = TVLocalTransferSource.root.appendingPathComponent(fileName)
        try FileManager.default.createDirectory(
            at: TVLocalTransferSource.root,
            withIntermediateDirectories: true
        )
        try waveFixture(duration: 2).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        var song = fixture.song("synthetic-playback")
        song.sourceID = source.id
        song.filePath = "/\(fileName)"
        song.fileFormat = .wav
        let fileValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        song.fileSize = Int64(fileValues.fileSize ?? 0)
        let store = fixture.store()
        store.reload()
        fixture.library.addSongs([song], pruneMissingSongs: false)
        await fixture.library.waitForPendingIndex()
        for _ in 0..<100 where store.song(song.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.song(song.id))
        XCTAssertTrue(store.playResolvedQueue(songIDs: [song.id], shuffled: false))

        let deadline = Date().addingTimeInterval(8)
        var reachedPlaybackProgress = false
        while Date() < deadline {
            if store.engine.currentTime > 0 {
                reachedPlaybackProgress = true
                break
            }
            if case .failed(let message) = store.engine.status {
                XCTFail("Synthetic WAV playback failed: \(message)")
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(reachedPlaybackProgress)
        while fixture.library.recentlyPlayedSongs(limit: 1).isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(fixture.library.recentlyPlayedSongs(limit: 1).map(\.id), [song.id])
        XCTAssertEqual(store.recentlyPlayed.map(\.id), [song.id])
        store.engine.stop()
    }

    func testToggleLikedWithTenThousandSongsRecordsSynchronousRefreshCost() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let songs = (0..<10_000).map { index -> Song in
            var song = fixture.song("bulk-\(index)")
            song.filePath = "/Music/bulk-\(index).mp3"
            return song
        }
        fixture.library.addSongs(songs, pruneMissingSongs: false)
        await fixture.library.waitForPendingIndex()
        let deadline = Date().addingTimeInterval(5)
        while store.songs.count != songs.count, Date() < deadline {
            await Task.yield()
        }
        XCTAssertEqual(store.songs.count, songs.count)

        let likedIDs = (0..<5_000).map { "bulk-\($0)" }
        let revisionAfterLoad = store.recommendationRevision
        fixture.library.replaceLikedSongs(
            fromSourceID: fixture.source.id,
            with: likedIDs
        )
        for _ in 0..<500 where store.recommendationRevision == revisionAfterLoad {
            await Task.yield()
        }
        XCTAssertEqual(likedIDs.count, fixture.library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).count)

        let revisionBefore = store.recommendationRevision
        let clock = ContinuousClock()
        let start = clock.now
        store.toggleLiked("bulk-5000")
        let elapsed = start.duration(to: clock.now)
        let synchronousRevisionDelta = store.recommendationRevision - revisionBefore

        var eventualRevision = store.recommendationRevision
        for _ in 0..<100 {
            await Task.yield()
            eventualRevision = max(eventualRevision, store.recommendationRevision)
        }
        let eventualRevisionDelta = eventualRevision - revisionBefore
        print("TV 10K toggleLiked elapsed=\(elapsed), synchronousRevisionDelta=\(synchronousRevisionDelta), eventualRevisionDelta=\(eventualRevisionDelta)")

        XCTAssertTrue(store.isLiked("bulk-5000"))
        XCTAssertGreaterThanOrEqual(synchronousRevisionDelta, 1)
    }

    func testSourcesOnlyLANFinishScansTheSourcesTheTVCanScan() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // 拒绝连接的端口:扫描很快失败,这里只看收尾请求会不会、对哪些源发起批量扫描。
        let transferred = MusicSource(id: "transferred-\(UUID().uuidString)", name: "Transferred",
                                      type: .webdav, host: "127.0.0.1", port: 9)
        try fixture.sources.addDurably(transferred)
        let store = fixture.store()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)

        let plainFinish = await store.applyLANStage(.finish(LANFinishRequest()), requestSerial: 1)
        XCTAssertTrue(plainFinish)
        XCTAssertNil(store.rereadAllTagsProgress)

        let sourcesOnlyFinish = await store.applyLANStage(
            .finish(LANFinishRequest(scanSources: true, skippedLibrarySongCount: 400_000)),
            requestSerial: 2
        )
        XCTAssertTrue(sourcesOnlyFinish)
        // 本机文件夹源(fixture.source)不能在 TV 上扫,只扫传来的 WebDAV。
        let progress = try XCTUnwrap(store.rereadAllTagsProgress)
        XCTAssertEqual(progress.total, 1)
        XCTAssertEqual(progress.sourceName, transferred.name)
        let deadline = Date().addingTimeInterval(30)
        while store.rereadAllTagsProgress != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(store.rereadAllTagsProgress)
        XCTAssertNil(store.activeScanSourceID)
    }

    func testScannerPublishesBeforeEnumerationFinishesAndCancellationDoesNotPrune() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("previously-scanned")])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        let lister = PausedDirectoryLister()
        let scan = Task { await store.runScan(source: fixture.source, lister: lister, dirs: ["/"]) }
        let deadline = Date().addingTimeInterval(8)
        while !(await lister.reachedChild), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reachedChild = await lister.reachedChild
        XCTAssertTrue(reachedChild)
        // 中途提交把整库重建合并进延后维护(约 3 秒),资料库稍后才看得到这批歌;
        // 行本身在提交返回前已经进了数据库(见下面的重开断言)。
        let visibleDeadline = Date().addingTimeInterval(8)
        while store.songs.count < 21, Date() < visibleDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(store.songs.count, 21)
        XCTAssertEqual(store.scanner.phase, .scanning)
        let firstID = TVScanPipelinePolicy.songID(sourceID: fixture.source.id, path: "/song-0.mp3")
        XCTAssertNotNil(store.song(firstID))
        let restartWhileScanning = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertNotNil(restartWhileScanning.song(id: firstID))
        store.cancelScan(sourceID: fixture.source.id)
        _ = await scan.value
        XCTAssertNotEqual(store.scanner.phase, .done)
        XCTAssertNotNil(fixture.library.song(id: "previously-scanned"))
        XCTAssertEqual(store.songs.count, 26)
        XCTAssertNil(fixture.sources.source(id: fixture.source.id)?.lastScannedAt)
        _ = await fixture.library.persistNowAndWait()
    }

    func testSourceChangeDuringFinalPersistenceCannotMarkScanComplete() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let gate = CommitGate()
        let store = fixture.store { library in
            await gate.wait()
            return await library.persistNowAndWait()
        }
        store.reload()
        let scan = Task {
            await store.runScan(source: fixture.source, lister: EmptyDirectoryLister(), dirs: ["/"])
        }
        let deadline = Date().addingTimeInterval(8)
        while !(await gate.entered), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        try fixture.sources.updateLocalDurably(fixture.source.id) { $0.host = "changed.example.invalid" }
        await gate.release()
        _ = await scan.value
        XCTAssertNil(fixture.sources.source(id: fixture.source.id)?.lastScannedAt)
        XCTAssertEqual(store.scanner.phase, .idle)
        XCTAssertNil(store.activeScanSourceID)
    }

    func testCompletedCheckpointWithinPersistedSecondCannotSkipFutureFiles() {
        let scanned = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(TVStore.canResumeScanCheckpoint(
            lastScannedAt: scanned, checkpointModifiedAt: scanned.addingTimeInterval(0.75)))
        XCTAssertTrue(TVStore.canResumeScanCheckpoint(
            lastScannedAt: scanned, checkpointModifiedAt: scanned.addingTimeInterval(2)))
        XCTAssertFalse(TVStore.canResumeScanCheckpoint(lastScannedAt: nil, checkpointModifiedAt: nil))
    }

    func testCancelDuringFinalPruningRestoresOldSongAndLikesDurably() async throws {
        try await assertFinalPruningRollback(changesAuthentication: false)
    }

    func testAuthenticationChangeDuringFinalPruningRestoresOldSongAndLikesDurably() async throws {
        try await assertFinalPruningRollback(changesAuthentication: true)
    }

    private func assertFinalPruningRollback(changesAuthentication: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old-liked")])
        fixture.library.toggleLiked(songID: "old-liked")
        _ = await fixture.library.persistNowAndWait()
        let gate = CommitGate()
        let store = fixture.store { library in
            await gate.wait()
            return await library.persistNowAndWait()
        }
        store.reload()
        let scan = Task {
            await store.runScan(source: fixture.source, lister: EmptyDirectoryLister(), dirs: ["/"])
        }
        let deadline = Date().addingTimeInterval(8)
        while !(await gate.entered), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        if changesAuthentication {
            try fixture.sources.updateLocalDurably(fixture.source.id) { $0.username = "another-user" }
        } else {
            store.cancelScan(sourceID: fixture.source.id)
        }
        await gate.release()
        _ = await scan.value
        XCTAssertEqual(store.scanner.phase, .idle)
        XCTAssertNil(fixture.sources.source(id: fixture.source.id)?.lastScannedAt)
        XCTAssertNotNil(fixture.library.song(id: "old-liked"))
        XCTAssertTrue(fixture.library.isLiked(songID: "old-liked"))
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertNotNil(restarted.song(id: "old-liked"))
        XCTAssertTrue(restarted.isLiked(songID: "old-liked"))
    }

    func testFailedFinalPruningRestoresOldSongAndLikesDurably() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old-liked")])
        fixture.library.toggleLiked(songID: "old-liked")
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store { _ in .failure(.snapshotPreparationFailed) }
        store.reload()
        _ = await store.runScan(source: fixture.source, lister: EmptyDirectoryLister(), dirs: ["/"])
        XCTAssertNotEqual(store.scanner.phase, .done)
        XCTAssertNil(fixture.sources.source(id: fixture.source.id)?.lastScannedAt)
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertNotNil(restarted.song(id: "old-liked"))
        XCTAssertTrue(restarted.isLiked(songID: "old-liked"))
    }

    func testTwoFactorTokenPersistsAcrossReloadAndIncomingSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.defaults.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        try fixture.sources.updateLocalDurably(fixture.source.id) {
            $0.type = .synology
            $0.host = "nas.example"
        }
        let registry = StreamResolverRegistry(endpointProbe: { _ in })
        await registry.register(TwoFactorResolver(token: "fixture-tv-trust"), for: [.synology])
        let store = fixture.store()
        store.reload()
        let error = await store.login2FA(sourceID: fixture.source.id, otp: "123456", registry: registry)
        XCTAssertNil(error)

        let reloaded = SourcesStore(storageDirectoryURL: fixture.directory)
        let trusted = try XCTUnwrap(reloaded.source(id: fixture.source.id))
        XCTAssertEqual(trusted.deviceId, "fixture-tv-trust")
        _ = try await registry.streamURL(for: fixture.song("music"), source: trusted, credential: nil)

        var incoming = trusted
        incoming.name = "Updated from phone"
        incoming.modifiedAt = Date().addingTimeInterval(60)
        incoming.deviceId = "another-device-token"
        let payload = try fixture.payload(songs: [fixture.song("book")], sources: [incoming])
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            payload, credentialReference: nil, destinationDirectory: fixture.directory
        ))
        reloaded.reloadFromDisk()
        let afterSync = try XCTUnwrap(reloaded.source(id: fixture.source.id))
        XCTAssertEqual(afterSync.name, incoming.name)
        XCTAssertEqual(afterSync.deviceId, "fixture-tv-trust")
        _ = try await registry.streamURL(for: fixture.song("book"), source: afterSync, credential: nil)
    }

    func testTwoFactorWithoutDeviceTokenDoesNotReportSavedAuthorization() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.defaults.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        let registry = StreamResolverRegistry()
        await registry.register(TwoFactorResolver(token: nil), for: [.local])
        let store = fixture.store()
        store.reload()
        let error = await store.login2FA(sourceID: fixture.source.id, otp: "123456", registry: registry)
        XCTAssertEqual(error, PMString("ext.tv.otp.failed"))
        XCTAssertNil(SourcesStore(storageDirectoryURL: fixture.directory).source(id: fixture.source.id)?.deviceId)
    }

    func testSynologyTrustSurvivesSnapshotWithUnrelatedDeletionHistory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var trusted = fixture.source
        trusted.type = .synology
        trusted.deviceId = "fixture-tv-trust"
        var deleted = trusted
        deleted.id = "unrelated-deleted-source"
        deleted.isDeleted = true
        deleted.deletedAt = Date()
        deleted.deviceId = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([MusicSourceDeletionRecord(tombstone: deleted)])
            .write(to: fixture.directory.appendingPathComponent(MusicSourceDeletionRecord.fileName))
        try encoder.encode([trusted]).write(to: fixture.directory.appendingPathComponent("sources.json"))
        var incoming = trusted
        incoming.name = "Updated from phone"
        incoming.modifiedAt = Date().addingTimeInterval(60)
        incoming.deviceId = "foreign-device-token"
        let sync = LibrarySnapshotSync(storageDirectoryURL: fixture.directory)
        let payload = try fixture.payload(songs: [fixture.song("book")], sources: [incoming])
        XCTAssertTrue(sync.installTVPayload(payload, credentialReference: nil,
                                            destinationDirectory: fixture.directory))
        let restored = SourcesStore(storageDirectoryURL: fixture.directory)
        XCTAssertEqual(restored.source(id: trusted.id)?.deviceId, "fixture-tv-trust")
        XCTAssertEqual(restored.source(id: trusted.id)?.name, incoming.name)
        XCTAssertTrue(restored.source(id: deleted.id)?.isDeleted == true)
    }

    /// 启用状态按设备:手机传来的快照不改电视上的启用 / 停用;电视单独关了 iCloud 同步的源整行留着。
    func testSnapshotInstallKeepsThisDevicesEnableChoiceAndOptedOutSources() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var shared = fixture.source
        shared.type = .webdav
        shared.isEnabled = false
        var privateSource = shared
        privateSource.id = "tv-private-source"
        privateSource.name = "Edited on the TV"
        privateSource.isEnabled = true
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([shared, privateSource])
            .write(to: fixture.directory.appendingPathComponent("sources.json"))
        var settings = MusicSourceDeviceSettings()
        settings.seed(from: [shared, privateSource])
        settings.setSyncsViaICloud(false, for: privateSource.id, localRow: privateSource)
        try settings.encoded()
            .write(to: fixture.directory.appendingPathComponent(MusicSourceDeviceSettings.fileName))

        var incomingShared = shared
        incomingShared.isEnabled = true
        incomingShared.name = "Renamed on the phone"
        incomingShared.modifiedAt = Date().addingTimeInterval(60)
        var incomingPrivate = privateSource
        incomingPrivate.name = "Edited on the phone"
        incomingPrivate.modifiedAt = Date().addingTimeInterval(60)
        let sync = LibrarySnapshotSync(storageDirectoryURL: fixture.directory)
        let payload = try fixture.payload(songs: [fixture.song("book")], sources: [incomingShared, incomingPrivate])
        XCTAssertTrue(sync.installTVPayload(payload, credentialReference: nil,
                                            destinationDirectory: fixture.directory))
        let restored = SourcesStore(storageDirectoryURL: fixture.directory)
        XCTAssertEqual(restored.source(id: shared.id)?.name, incomingShared.name)
        XCTAssertEqual(restored.source(id: shared.id)?.isEnabled, false)
        XCTAssertEqual(restored.source(id: privateSource.id)?.name, "Edited on the TV")
        XCTAssertFalse(restored.syncsViaICloud(privateSource.id))
    }

    func testCloudSourceRestoreKeepsLocalTrustAndRejectsForeignTrust() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var trusted = fixture.source
        trusted.type = .synology
        trusted.deviceId = "fixture-tv-trust"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let target = fixture.directory.appendingPathComponent("sources.json")
        try encoder.encode([trusted]).write(to: target)
        var incoming = trusted
        incoming.modifiedAt = Date().addingTimeInterval(60)
        incoming.deviceId = "foreign-device-token"
        var newSource = incoming
        newSource.id = "new-source"
        let record = CKRecord(recordType: "LibrarySnapshot")
        record["sourcesGz"] = (try (encoder.encode([incoming, newSource]) as NSData)
            .compressed(using: .zlib)) as CKRecordValue
        let sync = LibrarySnapshotSync(storageDirectoryURL: fixture.directory)
        XCTAssertTrue(sync.extractSourcesSnapshot(record, to: target, fm: .default))
        let restored = SourcesStore(storageDirectoryURL: fixture.directory)
        XCTAssertEqual(restored.source(id: trusted.id)?.deviceId, "fixture-tv-trust")
        XCTAssertNil(restored.source(id: newSource.id)?.deviceId)
    }

    func testPlaybackRequestsTwoFactorOnceAndIgnoresVerificationForPreviousSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.sources.updateLocalDurably(fixture.source.id) { $0.type = .synology }
        let first = fixture.song("chapter-1")
        let second = fixture.song("chapter-2")
        fixture.library.addSongs([first, second])
        await fixture.library.waitForPendingIndex()
        let store = fixture.store()
        store.reload(reloadLibrary: false)
        XCTAssertTrue(store.playResolvedQueue(songIDs: [first.id, second.id], shuffled: false, startingAt: first.id))
        store.engine.failPreparation(PMString("ext.tv.source.error.needs2FA"))
        store.playbackIssue = .needsTwoFactor(fixture.source.id)
        let firstRequest = try XCTUnwrap(store.playbackAuthentication)
        XCTAssertEqual(firstRequest.songID, first.id)
        XCTAssertEqual(firstRequest.source.id, fixture.source.id)
        store.playbackAuthentication = nil
        store.playbackIssue = .needsTwoFactor(fixture.source.id)
        XCTAssertNil(store.playbackAuthentication, "取消后同一次播放失败不能反复弹窗")

        XCTAssertTrue(store.playResolvedQueue(songIDs: [first.id, second.id], shuffled: false, startingAt: second.id))
        store.engine.failPreparation(PMString("ext.tv.source.error.needs2FA"))
        store.resumeAfterAuthentication(firstRequest)
        XCTAssertFalse(store.isLoading, "旧曲目的验证回调不能启动新曲目")
        store.playbackIssue = .needsTwoFactor(fixture.source.id)
        let secondRequest = try XCTUnwrap(store.playbackAuthentication)
        XCTAssertEqual(secondRequest.songID, second.id)
        store.resumeAfterAuthentication(secondRequest)
        XCTAssertTrue(store.isLoading)
        XCTAssertNil(store.playbackAuthentication)
        XCTAssertEqual(store.currentSongID, second.id)
        store.togglePlayPause()
    }

    func testRecoveryFailureBlocksMutationsUntilRecoverySucceeds() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("kept")])
        _ = await fixture.library.persistNowAndWait()
        let probe = RecoveryProbe()
        let store = TVStore(
            sourcesStore: fixture.sources, library: fixture.library, defaults: fixture.defaults,
            sessionStore: PlaybackSessionStore(url: fixture.directory.appendingPathComponent("session.json")),
            snapshotRecovery: {
                if probe.unavailable { throw CocoaError(.fileReadUnknown) }
                return false
            }
        )
        let firstRecovery = await store.retryPendingSnapshotImport()
        XCTAssertFalse(firstRecovery)
        store.toggleLiked("kept")
        store.setSourceEnabled(fixture.source.id, false)
        XCTAssertFalse(fixture.library.isLiked(songID: "kept"))
        XCTAssertEqual(fixture.sources.source(id: fixture.source.id)?.isEnabled, true)
        let otpResult = await store.login2FA(sourceID: fixture.source.id, otp: "000000")
        XCTAssertEqual(otpResult, PMString("ext.tv.persistence.failed"))
        XCTAssertFalse(store.saveManualCredential(sourceID: fixture.source.id, username: "test", password: "test"))
        let admitted = await store.runScan(source: fixture.source, lister: EmptyDirectoryLister(), dirs: ["/"])
        XCTAssertFalse(admitted)
        probe.unavailable = false
        let recovered = await store.retryPendingSnapshotImport()
        XCTAssertTrue(recovered)
        store.toggleLiked("kept")
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(MusicLibrary(storageDirectory: fixture.directory).isLiked(songID: "kept"))
    }

    func testDegradedSourcesCannotBecomeValidSnapshotBaseline() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = fixture.directory.appendingPathComponent("sources.json")
        let damaged = Data("not-valid-json".utf8)
        try damaged.write(to: url, options: .atomic)
        let degraded = SourcesStore(storageDirectoryURL: fixture.directory)
        XCTAssertFalse(degraded.hasCompleteSnapshot)
        XCTAssertThrowsError(try degraded.validatedSourcesForSnapshot())
        XCTAssertThrowsError(try degraded.addDurably(fixture.source))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        let store = TVStore(sourcesStore: degraded, library: fixture.library, defaults: fixture.defaults,
                            sessionStore: PlaybackSessionStore(url: fixture.directory.appendingPathComponent("session.json")))
        let installed = await store.applyLANPayload(try fixture.payload(songs: []), requestSerial: 1)
        XCTAssertFalse(installed)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testLegacyIdentityMigrationPreservesLikes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var legacy = fixture.song("legacy")
        legacy.id = SHA256.hash(data: Data("\(legacy.sourceID):\(legacy.filePath)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        fixture.library.addSongs([legacy])
        fixture.library.toggleLiked(songID: legacy.id)
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        let canonical = String(legacy.id.prefix(32))
        XCTAssertNotNil(store.song(canonical))
        XCTAssertNil(store.song(legacy.id))
        XCTAssertTrue(store.isLiked(canonical))
        _ = await fixture.library.persistNowAndWait()
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertNotNil(restarted.song(id: canonical))
        XCTAssertTrue(restarted.isLiked(songID: canonical))
    }

    func testSnapshotFailureRollsBackLibrarySourcesAndCredentialReferenceTogether() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old")])
        _ = await fixture.library.persistNowAndWait()
        let libraryURL = fixture.directory.appendingPathComponent("library-cache.json")
        let sourcesURL = fixture.directory.appendingPathComponent("sources.json")
        let referenceURL = fixture.directory.appendingPathComponent("paired-credential-reference.json")
        let oldLibrary = try Data(contentsOf: libraryURL)
        let oldSources = try Data(contentsOf: sourcesURL)
        let oldReference = try JSONEncoder().encode(UUID())
        try oldReference.write(to: referenceURL, options: .atomic)
        var writes = 0
        XCTAssertFalse(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [fixture.song("incoming")]),
            credentialReference: try JSONEncoder().encode(UUID()),
            destinationDirectory: fixture.directory,
            fileWriter: { data, url in
                writes += 1
                if writes == 3 { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            }
        ))
        XCTAssertEqual(try Data(contentsOf: libraryURL), oldLibrary)
        XCTAssertEqual(try Data(contentsOf: sourcesURL), oldSources)
        XCTAssertEqual(try Data(contentsOf: referenceURL), oldReference)
        XCTAssertFalse(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
    }

    func testCommittedSnapshotRecoversBeforeSQLiteImportAndRetainsLocalSongs() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let local = fixture.song("tv-only")
        fixture.library.addSongs([local])
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [fixture.song("incoming")]), credentialReference: nil,
            preservingSongs: [local], destinationDirectory: fixture.directory
        ))
        XCTAssertTrue(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
        let recovered = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        XCTAssertEqual(Set(recovered.songs.map(\.id)), ["incoming", "tv-only"])
        _ = await recovered.persistNowAndWait()
        try LibrarySnapshotSync.finishTVSnapshotImport(directory: fixture.directory)
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertEqual(Set(restarted.songs.map(\.id)), ["incoming", "tv-only"])
        XCTAssertFalse(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
    }

    func testIncompleteSnapshotCannotReplaceExistingLibrary() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("kept")])
        _ = await fixture.library.persistNowAndWait()
        let libraryURL = fixture.directory.appendingPathComponent("library-cache.json")
        let before = try Data(contentsOf: libraryURL)
        var payload = try fixture.payload(songs: [fixture.song("incoming")])
        payload.sourcesGz = nil
        XCTAssertFalse(LibrarySnapshotSync.shared.installTVPayload(
            payload, credentialReference: nil, destinationDirectory: fixture.directory
        ))
        XCTAssertEqual(try Data(contentsOf: libraryURL), before)
    }

    func testSnapshotPreservesLocalLikedMembership() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let track = fixture.song("liked-on-tv")
        fixture.library.addSongs([track])
        fixture.library.toggleLiked(songID: track.id)
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [track]), credentialReference: nil,
            destinationDirectory: fixture.directory
        ))
        let imported = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        XCTAssertTrue(imported.isLiked(songID: track.id))
        _ = await imported.persistNowAndWait()
        try LibrarySnapshotSync.finishTVSnapshotImport(directory: fixture.directory)
    }

    func testSQLiteImportFailureIsNotReportedAsPersistenceSuccess() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old")])
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [fixture.song("incoming")]), credentialReference: nil,
            destinationDirectory: fixture.directory
        ))
        let failing = MusicLibrary(
            storageDirectory: fixture.directory, preferExternalSnapshot: true,
            catalogSnapshotWriter: { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        )
        if case .success = await failing.persistNowAndWait() { XCTFail("Failed SQLite import must not acknowledge persistence") }
        let database = try LibraryCatalog(path: fixture.directory.appendingPathComponent("library-catalog.sqlite").path)
        XCTAssertEqual(try database.readingOneVersion { try $0.songIDSet(.everything) }.value, ["old"])
        XCTAssertTrue(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
        let recovered = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        _ = await recovered.persistNowAndWait()
        XCTAssertEqual(try database.readingOneVersion { try $0.songIDSet(.everything) }.value, ["incoming"])
        XCTAssertFalse(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
    }

    func testAlreadyImportedMarkerCannotOverwriteSubsequentChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old")])
        _ = await fixture.library.persistNowAndWait()
        XCTAssertTrue(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [fixture.song("incoming")]), credentialReference: nil,
            destinationDirectory: fixture.directory
        ))
        let imported = MusicLibrary(storageDirectory: fixture.directory, preferExternalSnapshot: true)
        _ = await imported.persistNowAndWait()
        // Leave the pending file behind, as after an interrupted/failed unlink.
        imported.addSongs([fixture.song("later")], pruneMissingSongs: false)
        imported.toggleLiked(songID: "later")
        _ = await imported.persistNowAndWait()
        XCTAssertFalse(try LibrarySnapshotSync.recoverTVSnapshot(directory: fixture.directory))
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertEqual(Set(restarted.songs.map(\.id)), ["incoming", "later"])
        XCTAssertTrue(restarted.isLiked(songID: "later"))
    }

    func testCorruptLocalSourcesFailClosedWithoutErasingSongs() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("kept")])
        _ = await fixture.library.persistNowAndWait()
        let libraryURL = fixture.directory.appendingPathComponent("library-cache.json")
        let before = try Data(contentsOf: libraryURL)
        let sourcesURL = fixture.directory.appendingPathComponent("sources.json")
        try Data("invalid-json".utf8).write(to: sourcesURL, options: .atomic)
        XCTAssertFalse(LibrarySnapshotSync.shared.installTVPayload(
            try fixture.payload(songs: [fixture.song("incoming")]), credentialReference: nil,
            destinationDirectory: fixture.directory
        ))
        XCTAssertEqual(try Data(contentsOf: libraryURL), before)
        XCTAssertEqual(try Data(contentsOf: sourcesURL), Data("invalid-json".utf8))
    }

    func testTurningShuffleOffRestoresCanonicalDuplicateOccurrence() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("a"), fixture.song("b"), fixture.song("c")])
        _ = await fixture.library.persistNowAndWait()
        let snapshot = PlaybackSessionSnapshot(
            queueSongIDs: ["a", "b", "a", "c"], currentSongID: "a", currentIndex: 2,
            currentTime: 40, duration: 200, wasPlaying: false, shuffleEnabled: true,
            shuffledIndices: [1, 2, 3, 0], shufflePosition: 1, repeatMode: .off,
            isAtTrackEnd: false
        )
        try PlaybackSessionStore(url: fixture.directory.appendingPathComponent("session.json")).save(snapshot)
        let store = fixture.store()
        store.reload()
        XCTAssertEqual(store.queueSongIDs, ["b", "a", "c", "a"])
        store.toggleShuffle()
        XCTAssertEqual(store.queueSongIDs, ["a", "b", "a", "c"])
        XCTAssertEqual(store.queueUpNextIDs, ["c"])
        await store.persistForLifecycle()
    }

    func testReceivedMusicOwnershipIsLimitedToThisTVContainer() throws {
        let sourceID = TVLocalTransferSource.sourceID
        let currentRoot = TVLocalTransferSource.root.standardizedFileURL.path
        let owned = MusicSource(id: sourceID, name: "Received", type: .local, basePath: currentRoot)
        XCTAssertTrue(TVLocalTransferSource.isOwned(owned))
        XCTAssertNotNil(TVPlaybackCoordinator.makeDirectReader(
            source: owned, filePath: "/Album/song.mp3", credential: nil
        ))

        var components = currentRoot.split(separator: "/").map(String.init)
        XCTAssertGreaterThanOrEqual(components.count, 5)
        components[components.count - 5] = "84A53263-830F-49AF-8B0F-6F0442C8F9D1"
        let migratedRoot = "/" + components.joined(separator: "/")
        var migrated = owned
        migrated.basePath = migratedRoot
        XCTAssertTrue(TVLocalTransferSource.isOwned(migrated))

        var foreign = owned
        foreign.id = "phone-local-source"
        foreign.basePath = "/private/var/mobile/Containers/Data/Application/31F463AE-70DC-4B0D-8162-A21A391C4520/Documents/LocalMusic"
        XCTAssertFalse(TVLocalTransferSource.isOwned(foreign))
        XCTAssertNil(TVPlaybackCoordinator.makeDirectReader(
            source: foreign, filePath: "/Album/song.mp3", credential: nil
        ))

        var wrongID = owned
        wrongID.id = UUID().uuidString
        XCTAssertFalse(TVLocalTransferSource.isOwned(wrongID))
        var subdirectory = owned
        subdirectory.basePath = currentRoot + "/Album"
        XCTAssertFalse(TVLocalTransferSource.isOwned(subdirectory))
        var wrongType = owned
        wrongType.type = .smb
        XCTAssertFalse(TVLocalTransferSource.isOwned(wrongType))
    }

    func testArtistArtworkScanRetainsImageAndReadsOnlyOwnedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        let source = try store.prepareTransferSource()
        let folderName = "Artist Artwork \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let imageURL = folder.appendingPathComponent("Artist.jpg")
        try artworkImage().write(to: imageURL)
        let path = "/\(folderName)/Artist.jpg"
        let result = await store.scanner.scan(source: source, lister: TVLocalDirectoryLister(),
            dirs: ["/\(folderName)"], credential: nil, existingSongs: [],
            onSkeletonBatch: { _ in }, onMetadataBatch: { _ in })
        XCTAssertTrue(result.enumerationCompleted)
        XCTAssertTrue(result.songs.isEmpty)
        let item = try XCTUnwrap(result.resumeState.index.values.first(where: { $0.path == path }))
        XCTAssertEqual(item.parentPath, "/\(folderName)")
        let data = await TVArtistArtworkReader.read(reference: path, source: source, credential: nil)
        XCTAssertNotNil(data.flatMap(UIImage.init(data:)))
        let traversal = await TVArtistArtworkReader.read(reference: "../Artist.jpg", source: source, credential: nil)
        XCTAssertNil(traversal)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.jpg"), withDestinationURL: imageURL)
        let linked = await TVArtistArtworkReader.read(reference: "/\(folderName)/linked.jpg", source: source, credential: nil)
        XCTAssertNil(linked)
    }

    func testResumedScanRevisitsPendingCueDirectoryWithoutRetainingWholeFile() {
        let completed = SourceSyncIndexedItem(
            stableKey: "path:/music/other", path: "/music/other", parentPath: "/music",
            isDirectory: true, size: 0, modifiedDate: nil, revision: nil, seenEpoch: 1
        )
        let pending = SourceSyncIndexedItem(
            stableKey: "path:/music/cue", path: "/music/cue", parentPath: "/music",
            isDirectory: true, size: 0, modifiedDate: nil, revision: nil, seenEpoch: 0
        )
        let wholeFile = SourceSyncIndexedItem(
            stableKey: "path:/music/cue/album.wav", path: "/music/cue/album.wav",
            parentPath: "/music/cue", isDirectory: false, songIDs: ["whole-file"],
            size: 100, modifiedDate: nil, revision: nil, seenEpoch: 1
        )
        let otherFile = SourceSyncIndexedItem(
            stableKey: "path:/music/other/song.wav", path: "/music/other/song.wav",
            parentPath: "/music/other", isDirectory: false, songIDs: ["finished-song"],
            size: 100, modifiedDate: nil, revision: nil, seenEpoch: 1
        )
        let checkpoint = SourceScanResumeState(
            pendingDirectories: ["/music/cue"],
            encounteredSongIDs: ["whole-file", "finished-song"],
            index: Dictionary(uniqueKeysWithValues: [completed, pending, wholeFile, otherFile].map {
                ($0.stableKey, $0)
            })
        )

        let resumed = TVSourceScanner.reconciledResumeState(checkpoint)

        XCTAssertEqual(resumed.encounteredSongIDs, ["finished-song"])
        XCTAssertNil(resumed.index[wholeFile.stableKey])
        XCTAssertNotNil(resumed.index[otherFile.stableKey])
        XCTAssertNotNil(resumed.index[pending.stableKey])
    }

    private struct MissingChildLister: TVDirectoryLister {
        func list(_ path: String) async throws -> [TVDirEntry] {
            guard path == "/" else { throw SourceError.pathNotFound(path) }
            return [
                TVDirEntry(name: "kept.mp3", isDir: false, size: 1_000, path: "/kept.mp3"),
                TVDirEntry(name: "gone", isDir: true, size: 0, path: "/gone"),
            ]
        }
    }

    func testScanSkipsAFolderDeletedOnTheDriveWithoutPruning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        let result = await store.scanner.scan(source: fixture.source, lister: MissingChildLister(),
            dirs: ["/"], credential: nil, existingSongs: [],
            onSkeletonBatch: { _ in }, onMetadataBatch: { _ in })
        XCTAssertTrue(result.canCommit)
        XCTAssertFalse(result.canPrune)
        XCTAssertTrue(result.songs.contains { $0.filePath == "/kept.mp3" })
    }

    func testScanStillFailsWhenTheSelectedFolderIsGone() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        let result = await store.scanner.scan(source: fixture.source, lister: MissingChildLister(),
            dirs: ["/gone"], credential: nil, existingSongs: [],
            onSkeletonBatch: { _ in }, onMetadataBatch: { _ in })
        XCTAssertFalse(result.canCommit)
        if case .enumerationFailed = result.completion {} else { XCTFail("Expected the missing root to fail the scan") }
    }

    func testUnreadableCueSheetDoesNotBlockPruning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        let source = try store.prepareTransferSource()
        let folderName = "TV Bad Cue \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture().write(to: folder.appendingPathComponent("Album.wav"))
        try Data("not a cue sheet".utf8).write(to: folder.appendingPathComponent("Album.cue"))
        let result = await store.scanner.scan(source: source, lister: TVLocalDirectoryLister(),
            dirs: ["/\(folderName)"], credential: nil, existingSongs: [],
            onSkeletonBatch: { _ in }, onMetadataBatch: { _ in })
        XCTAssertTrue(result.canPrune)
        XCTAssertTrue(result.songs.contains { $0.filePath == "/\(folderName)/Album.wav" })
    }

    func testReceivedMusicAdaptersListAndReadOnlyInsideManagedRoot() async throws {
        let folderName = "TV Transfer QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data((0..<128).map(UInt8.init))
        let audio = folder.appendingPathComponent("Live & 中文.mp3")
        try bytes.write(to: audio)
        try Data([7]).write(to: folder.appendingPathComponent(".hidden.mp3"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("linked.mp3"), withDestinationURL: audio
        )

        let lister = TVLocalDirectoryLister()
        let rootEntries = try await lister.list("/")
        XCTAssertTrue(rootEntries.contains { $0.isDir && $0.path == "/\(folderName)" })
        let entries = try await lister.list("/\(folderName)")
        XCTAssertEqual(entries.map(\.name), ["Live & 中文.mp3"])

        let reader = TVLocalByteRangeReader(filePath: "/\(folderName)/Live & 中文.mp3")
        let length = try await reader.contentLength()
        let slice = try await reader.read(offset: 17, length: 23)
        XCTAssertEqual(length, Int64(bytes.count))
        XCTAssertEqual(slice, bytes.subdata(in: 17..<40))
        await reader.close()
        XCTAssertThrowsError(try TVLocalTransferSource.url(for: "../outside.mp3"))
        XCTAssertThrowsError(try TVLocalTransferSource.url(for: "/\(folderName)/linked.mp3"))
    }

    func testReceivedMusicScanAddsThenPrunesDeletedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV Scan QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Transferred.wav")
        try waveFixture().write(to: audio)
        let path = "/\(folderName)/Transferred.wav"
        let songID = TVScanPipelinePolicy.songID(sourceID: source.id, path: path)

        let added = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(added)
        XCTAssertEqual(store.scanner.phase, .done)
        XCTAssertNotNil(fixture.library.song(id: songID))
        XCTAssertEqual(fixture.library.song(id: songID)?.filePath, path)

        try FileManager.default.removeItem(at: audio)
        let pruned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(pruned)
        XCTAssertEqual(store.scanner.phase, .done)
        XCTAssertNil(fixture.library.song(id: songID))
        XCTAssertNil(store.song(songID))
    }

    func testMassDisappearanceIsHeldAndReportedUntilLaterFullScansConfirm() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV Hold QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wave = waveFixture()
        for index in 0..<60 {
            try wave.write(to: folder.appendingPathComponent("Track \(index).wav"))
        }
        func scan() async -> Bool {
            await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        }
        func count() -> Int { fixture.library.songs.filter { $0.sourceID == source.id }.count }

        let added = await scan()
        XCTAssertTrue(added)
        let scanned = count()
        XCTAssertGreaterThanOrEqual(scanned, 60)
        XCTAssertNil(store.catalogDeletionHolds[source.id])

        for index in 0..<50 {
            try FileManager.default.removeItem(at: folder.appendingPathComponent("Track \(index).wav"))
        }
        // 一次少了一大批:先留着,源页写明留了几首、还要再完整扫描几次。
        let first = await scan()
        XCTAssertTrue(first)
        XCTAssertEqual(count(), scanned)
        XCTAssertEqual(store.catalogDeletionHolds[source.id], TVCatalogDeletionHold(songCount: 50, remainingScans: 2))
        let second = await scan()
        XCTAssertTrue(second)
        XCTAssertEqual(store.catalogDeletionHolds[source.id], TVCatalogDeletionHold(songCount: 50, remainingScans: 1))
        let third = await scan()
        XCTAssertTrue(third)
        XCTAssertEqual(count(), scanned - 50)
        XCTAssertNil(store.catalogDeletionHolds[source.id])
    }

    func testCatalogRemovalModeIsOfferedOnlyForServerCatalogsAndPersists() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let server = MusicSource(id: UUID().uuidString, name: "Navidrome", type: .navidrome)
        try fixture.sources.addDurably(server)
        let store = fixture.store()
        XCTAssertTrue(store.supportsCatalogRemovalModeChoice(sourceID: server.id))
        XCTAssertFalse(store.supportsCatalogRemovalModeChoice(sourceID: fixture.source.id))
        XCTAssertEqual(store.catalogRemovalMode(for: server.id), .confirmFirst)

        store.setCatalogRemovalMode(.immediate, for: server.id)
        store.setCatalogRemovalMode(.immediate, for: fixture.source.id)
        XCTAssertEqual(store.catalogRemovalMode(for: server.id), .immediate)
        // 文件型源没有这个选择,扫描照旧先留着大批消失的歌。
        XCTAssertEqual(store.catalogRemovalMode(for: fixture.source.id), .confirmFirst)
        XCTAssertTrue(
            fixture.defaults.stringArray(forKey: "tv.immediateCatalogRemovalSourceIDs")?.contains(server.id) == true
        )

        store.setCatalogRemovalMode(.confirmFirst, for: server.id)
        XCTAssertEqual(store.catalogRemovalMode(for: server.id), .confirmFirst)
    }

    func testFolderRescanReconcilesOnlyThatFolderAndItsSubfolders() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV Folder Rescan QA \(UUID().uuidString)"
        let root = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        let inside = root.appendingPathComponent("Inside", isDirectory: true)
        let nested = inside.appendingPathComponent("Nested", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        for folder in [nested, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        func songID(_ relative: String) -> String {
            TVScanPipelinePolicy.songID(sourceID: source.id, path: "/\(folderName)/\(relative)")
        }
        for file in ["Inside/Kept.wav", "Inside/Deleted.wav", "Inside/Nested/Nested.wav", "Outside/Gone.wav"] {
            try waveFixture().write(to: root.appendingPathComponent(file))
        }
        let scanned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(scanned)
        let lastScannedAt = fixture.sources.source(id: source.id)?.lastScannedAt
        let directories = fixture.sources.source(id: source.id)?.scannedDirectories

        try FileManager.default.removeItem(at: root.appendingPathComponent("Inside/Deleted.wav"))
        try waveFixture().write(to: root.appendingPathComponent("Inside/Nested/Added.wav"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Outside/Gone.wav"))
        try waveFixture().write(to: root.appendingPathComponent("Outside/NotYet.wav"))

        XCTAssertTrue(store.canRescanFolder(sourceID: source.id))
        let outcome = await store.rescanFolder(
            sourceID: source.id,
            anchor: LibraryFolderRescanAnchor(songID: songID("Inside/Kept.wav"), levelsAbove: 0)
        )
        XCTAssertEqual(outcome, .completed)
        XCTAssertNotNil(fixture.library.song(id: songID("Inside/Kept.wav")))
        XCTAssertNil(fixture.library.song(id: songID("Inside/Deleted.wav")))
        XCTAssertNotNil(fixture.library.song(id: songID("Inside/Nested/Nested.wav")))
        XCTAssertNotNil(fixture.library.song(id: songID("Inside/Nested/Added.wav")))
        // 文件夹外不动:磁盘上删掉的还在、新加的没收进来,等整源扫描再说。
        XCTAssertNotNil(fixture.library.song(id: songID("Outside/Gone.wav")))
        XCTAssertNil(fixture.library.song(id: songID("Outside/NotYet.wav")))
        XCTAssertEqual(fixture.sources.source(id: source.id)?.lastScannedAt, lastScannedAt)
        XCTAssertEqual(fixture.sources.source(id: source.id)?.scannedDirectories, directories)
    }

    func testRestoreFileTagsDropsTVEditAndRereadsTheFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV Restore Tags QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try taggedWaveFixture(title: "File Title", album: "File Album")
            .write(to: folder.appendingPathComponent("Tagged.wav"))
        let songID = TVScanPipelinePolicy.songID(sourceID: source.id, path: "/\(folderName)/Tagged.wav")
        let scanned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"], rereadMetadata: true)
        XCTAssertTrue(scanned)

        // 相当于电视上匹配信息改了标题和专辑:库里换了值、打了标记、台账里记了一笔。
        var edited = try XCTUnwrap(fixture.library.song(id: songID))
        XCTAssertEqual(edited.title, "File Title")
        let editedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        edited.title = "Scraped Title"
        edited.albumTitle = "Scraped Album"
        edited.userMetadataEditedAt = editedAt
        fixture.library.replaceSong(edited)
        await TVMetadataOverrideStore.shared.record(
            songID: songID, kind: .chosen, editedAt: editedAt, fields: nil, cover: nil, lyrics: nil
        )

        let result = await store.metadataScraper.restoreFileTags(songIDs: [songID]) { _ in }
        XCTAssertTrue(result.isFinished)
        XCTAssertEqual(result.completed, 1)
        let restored = try XCTUnwrap(fixture.library.song(id: songID))
        XCTAssertEqual(restored.title, "File Title")
        XCTAssertEqual(restored.albumTitle, "File Album")
        XCTAssertNil(restored.userMetadataEditedAt)
        let ledger = await TVMetadataOverrideStore.shared.allEntries()
        XCTAssertFalse(ledger.contains { $0.songID == songID })
    }

    func testRestoreFileTagsRegroupsCueAlbumSplitByScrape() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV CUE Restore QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture(duration: 6).write(to: folder.appendingPathComponent("Album.wav"))
        // 整张没写 PERFORMER:专辑归属全靠 CUE 里的专辑名,补全最容易把它拆开。
        try Data("""
        TITLE "Live Tape"
        FILE "Album.wav" WAVE
          TRACK 01 AUDIO
            TITLE "First"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Second"
            INDEX 01 00:02:00
          TRACK 03 AUDIO
            TITLE "Third"
            INDEX 01 00:04:00
        """.utf8).write(to: folder.appendingPathComponent("Album.cue"))
        let scanned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(scanned)
        func tracks() -> [Song] {
            fixture.library.songs
                .filter { $0.cueSheetPath == "/\(folderName)/Album.cue" }
                .sorted { ($0.cueStartTime ?? 0) < ($1.cueStartTime ?? 0) }
        }
        let original = tracks()
        XCTAssertEqual(original.map(\.title), ["First", "Second", "Third"])
        XCTAssertEqual(Set(original.map(\.albumID)).count, 1)

        // 旧版本「补全专辑信息」的样子:前两轨各填上了在线结果的艺术家、专辑艺术家和碟号,
        // 轨号也被换了,各自成了一张专辑。只补空缺的改动不打「用户编辑」标记,只记在台账里。
        for index in 0..<2 {
            var song = original[index]
            song.artistName = "Online Artist \(index)"
            song.albumArtistName = "Online Album Artist \(index)"
            song.discNumber = 2
            song.trackNumber = 9 + index
            fixture.library.replaceSong(song)
            await TVMetadataOverrideStore.shared.record(
                songID: song.id, kind: .filledMissing, editedAt: Date(),
                fields: song.scrapeFields, cover: nil, lyrics: nil
            )
        }
        XCTAssertEqual(Set(tracks().map(\.albumID)).count, 3)
        let hasLocalChanges = await store.metadataScraper.hasLocalTagChanges(songIDs: [original[0].id])
        XCTAssertTrue(hasLocalChanges)

        // 只对还留在原专辑里的第三轨点「恢复文件标签」,同一张 CUE 的另外两轨一起回来。
        let result = await store.metadataScraper.restoreFileTags(songIDs: [original[2].id]) { _ in }
        XCTAssertTrue(result.isFinished)
        XCTAssertEqual(result.completed, 3)
        let restored = tracks()
        XCTAssertEqual(restored.map(\.title), ["First", "Second", "Third"])
        XCTAssertEqual(restored.map(\.trackNumber), [1, 2, 3])
        XCTAssertEqual(restored.map(\.discNumber), original.map(\.discNumber))
        XCTAssertEqual(restored.map(\.artistName), original.map(\.artistName))
        XCTAssertEqual(restored.map(\.albumArtistName), original.map(\.albumArtistName))
        XCTAssertEqual(Set(restored.map(\.albumID)), Set(original.map(\.albumID)))
        let ledger = await TVMetadataOverrideStore.shared.allEntries()
        XCTAssertFalse(ledger.contains { entry in original.contains { $0.id == entry.songID } })
    }

    func testIncrementalAlbumScanPreservesPreviousArtworkLikesAndScopeAcrossReload() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var old = fixture.song("previous-album")
        old.artistName = "QA Artist"
        old.albumTitle = "Previous Album"
        old.coverArtFileName = "/Old/cover.jpg"
        fixture.library.addSongs([old])
        fixture.library.toggleLiked(songID: old.id)
        await fixture.library.updateAutomaticArtistArtworkCatalogOffMain(SourceArtistArtworkCatalog(
            sourceID: fixture.source.id,
            index: [
                "song": SourceSyncIndexedItem(stableKey: "song", path: old.filePath,
                    parentPath: "/Old", isDirectory: false, songIDs: [old.id],
                    size: 0, modifiedDate: nil, revision: nil),
                "portrait": SourceSyncIndexedItem(stableKey: "portrait", path: "/Old/QA Artist.jpg",
                    displayName: "QA Artist.jpg", parentPath: "/Old", isDirectory: false,
                    size: 100, modifiedDate: nil, revision: "old")
            ]
        ))
        let portrait = try XCTUnwrap(fixture.library.song(id: old.id)?.artistArtworkFileName)
        try fixture.sources.updateDurably(fixture.source.id) {
            $0.extraConfig = MusicSource.encodeScannedDirectories(["/"], into: $0.extraConfig, type: $0.type)
        }
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        let folderName = "TV Incremental QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture().write(to: folder.appendingPathComponent("New.wav"))
        let path = "/\(folderName)/New.wav"
        let newID = TVScanPipelinePolicy.songID(sourceID: fixture.source.id, path: path)
        for _ in 0..<2 {
            let admitted = await store.runScan(source: fixture.source, lister: TVLocalDirectoryLister(),
                dirs: ["/\(folderName)"], mode: .incremental)
            XCTAssertTrue(admitted)
            XCTAssertEqual(store.scanner.phase, .done)
            XCTAssertEqual(fixture.library.songs.count, 2)
            XCTAssertNotNil(fixture.library.song(id: newID))
            XCTAssertEqual(fixture.library.song(id: old.id)?.coverArtFileName, old.coverArtFileName)
            XCTAssertEqual(fixture.library.song(id: old.id)?.artistArtworkFileName, portrait)
            XCTAssertTrue(fixture.library.isLiked(songID: old.id))
            XCTAssertEqual(fixture.sources.source(id: fixture.source.id)?.scannedDirectories, ["/"])
        }
        _ = await fixture.library.persistNowAndWait()
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertNotNil(restarted.song(id: newID))
        XCTAssertEqual(restarted.song(id: old.id)?.coverArtFileName, old.coverArtFileName)
        XCTAssertEqual(restarted.song(id: old.id)?.artistArtworkFileName, portrait)
        XCTAssertTrue(restarted.isLiked(songID: old.id))
    }

    func testEmptyIncrementalDirectoryKeepsPreviouslyScannedAlbum() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.library.addSongs([fixture.song("old")])
        _ = await fixture.library.persistNowAndWait()
        let store = fixture.store()
        store.reload()
        let admitted = await store.runScan(source: fixture.source, lister: EmptyDirectoryLister(),
            dirs: ["/New"], mode: .incremental)
        XCTAssertTrue(admitted)
        XCTAssertEqual(store.scanner.phase, .done)
        XCTAssertNotNil(fixture.library.song(id: "old"))
        XCTAssertEqual(fixture.sources.source(id: fixture.source.id)?.songCount, 1)
    }

    func testUnchangedRescanSkipsLibraryCommitsAndKeepsSong() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV Rescan QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture().write(to: folder.appendingPathComponent("Unchanged.wav"))
        let songID = TVScanPipelinePolicy.songID(sourceID: source.id, path: "/\(folderName)/Unchanged.wav")

        let first = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(first)
        let scanned = try XCTUnwrap(fixture.library.storedSong(id: songID))
        XCTAssertTrue(fixture.library.matchesStoredSong(scanned))

        let second = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(second)
        XCTAssertEqual(store.scanner.phase, .done)
        XCTAssertGreaterThan(store.scanUnchangedSkippedCount, 0)
        XCTAssertEqual(fixture.library.storedSong(id: songID), scanned)
        XCTAssertNotNil(store.song(songID))
    }

    func testRescanReadsTrackLyricsAddedBesideExistingCueImage() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let folderName = "TV CUE Lyrics QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture(duration: 4).write(to: folder.appendingPathComponent("Album.wav"))
        try Data("""
        FILE "Album.wav" WAVE
          TRACK 01 AUDIO
            TITLE "First"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Second"
            INDEX 01 00:02:00
        """.utf8).write(to: folder.appendingPathComponent("Album.cue"))
        func firstTrack() -> Song? {
            fixture.library.songs.first {
                $0.cueSheetPath == "/\(folderName)/Album.cue" && $0.trackNumber == 1
            }
        }
        // 重扫的读标签放在扫描之后的后台维护里,要像在前台时一样跑起来。
        store.setSceneActiveForTesting(true)

        let first = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(first)
        XCTAssertNil(firstTrack()?.lyricsText)

        // 已入库的分轨,后来才在目录里补上它自己的歌词文件。
        try Data("[00:00.00]first track lyric line\n".utf8)
            .write(to: folder.appendingPathComponent("01 First.lrc"))
        let second = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(second)
        // 扫完这一轨先记上新歌词文件,随后由后台补读读进来。
        XCTAssertEqual(firstTrack()?.lyricsFileName, "/\(folderName)/01 First.lrc")
        let deadline = Date().addingTimeInterval(30)
        while firstTrack()?.lyricsText == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(firstTrack()?.lyricsText, "first track lyric line")
    }

    // MARK: 用户反馈:CUE 分轨重扫后的评分、简介与改动

    /// 一张整轨 WAV + CUE 的专辑放进本机接收目录,返回目录名、CUE 路径与按起点排好的分轨。
    private func makeCueAlbum(
        in fixture: Fixture,
        store: TVStore,
        source: MusicSource,
        secondTitle: String = "Second"
    ) async throws -> (folderName: String, folder: URL, cuePath: String) {
        let folderName = "TV CUE Feedback QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try waveFixture(duration: 6).write(to: folder.appendingPathComponent("Album.wav"))
        try cueSheet(secondTitle: secondTitle).write(to: folder.appendingPathComponent("Album.cue"))
        let scanned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(scanned)
        return (folderName, folder, "/\(folderName)/Album.cue")
    }

    private func cueSheet(secondTitle: String) -> Data {
        Data("""
        PERFORMER "Sheet Artist"
        TITLE "Sheet Album"
        REM DATE 2001
        FILE "Album.wav" WAVE
          TRACK 01 AUDIO
            TITLE "First"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "\(secondTitle)"
            INDEX 01 00:02:00
          TRACK 03 AUDIO
            TITLE "Third"
            INDEX 01 00:04:00
        """.utf8)
    }

    private func cueTracks(_ fixture: Fixture, cuePath: String) -> [Song] {
        fixture.library.songs
            .filter { $0.cueSheetPath == cuePath }
            .sorted { ($0.cueStartTime ?? 0) < ($1.cueStartTime ?? 0) }
    }

    /// 全量扫描、重新读取全部标签之后,分轨的评分评论、红心、专辑评分和专辑简介都还在。
    func testFullRescanAndRereadKeepCueTrackReviewsLikesAndAlbumInsight() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let album = try await makeCueAlbum(in: fixture, store: store, source: source)
        defer { try? FileManager.default.removeItem(at: album.folder) }
        let original = cueTracks(fixture, cuePath: album.cuePath)
        XCTAssertEqual(original.map(\.title), ["First", "Second", "Third"])
        let second = original[1]
        let albumID = try XCTUnwrap(second.albumID)
        XCTAssertEqual(Set(original.map(\.albumID)), [albumID])

        fixture.library.updateLibraryReview(for: .song(second.id), rating: 4, comment: "track note")
        fixture.library.updateLibraryReview(for: .album(albumID), rating: 5, comment: "album note")
        fixture.library.toggleLiked(songID: second.id)
        let subject = LibraryInsightSubject.album(
            title: second.albumTitle ?? "", artist: second.albumArtistName ?? second.artistName ?? "",
            year: second.year, genres: [], tracks: original.map(\.title)
        )
        let insightID = subject.recordID()
        fixture.library.saveLibraryInsightRecord(LibraryInsightRecord(
            id: insightID, kind: .album, albumTitle: subject.albumTitle, artistName: subject.artistName,
            summary: "my own album intro", tags: ["live"], isUserEdited: true, updatedAt: Date()
        ))
        _ = await fixture.library.persistNowAndWait()

        func assertMarksSurvive(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
            let tracks = cueTracks(fixture, cuePath: album.cuePath)
            XCTAssertEqual(tracks.map(\.id), original.map(\.id), "\(step): CUE track ids", file: file, line: line)
            XCTAssertEqual(fixture.library.libraryReview(for: .song(second.id))?.rating, 4, step, file: file, line: line)
            XCTAssertEqual(fixture.library.libraryReview(for: .song(second.id))?.comment, "track note", step, file: file, line: line)
            XCTAssertEqual(fixture.library.libraryReview(for: .album(albumID))?.rating, 5, step, file: file, line: line)
            XCTAssertEqual(fixture.library.libraryReview(for: .album(albumID))?.comment, "album note", step, file: file, line: line)
            XCTAssertTrue(fixture.library.isLiked(songID: second.id), step, file: file, line: line)
            XCTAssertEqual(fixture.library.libraryInsightRecord(id: insightID)?.summary, "my own album intro",
                           step, file: file, line: line)
            XCTAssertEqual(Set(tracks.map(\.albumID)), [albumID], "\(step): album grouping", file: file, line: line)
        }

        let full = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"], mode: .full)
        XCTAssertTrue(full)
        assertMarksSurvive("full rescan")

        let reread = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"],
                                         rereadMetadata: true)
        XCTAssertTrue(reread)
        assertMarksSurvive("reread all tags")

        let incremental = await store.runScan(source: source, lister: TVLocalDirectoryLister(),
                                              dirs: ["/\(album.folderName)"], mode: .incremental)
        XCTAssertTrue(incremental)
        assertMarksSurvive("incremental rescan")

        // 重启后从数据库读回来也还在。
        _ = await fixture.library.persistNowAndWait()
        let restarted = MusicLibrary(storageDirectory: fixture.directory)
        XCTAssertEqual(restarted.libraryReview(for: .song(second.id))?.comment, "track note")
        XCTAssertEqual(restarted.libraryReview(for: .album(albumID))?.rating, 5)
        XCTAssertEqual(restarted.libraryInsightRecord(id: insightID)?.summary, "my own album intro")
    }

    /// 只改了 CUE 里某一轨的曲名(整轨音频没动):增量扫描读得到。
    func testIncrementalRescanPicksUpEditedCueSheet() async throws {
        try await assertRescanPicksUpEditedCueSheet(mode: .incremental, rereadMetadata: false)
    }

    /// 同上,全量扫描读得到。
    func testFullRescanPicksUpEditedCueSheet() async throws {
        try await assertRescanPicksUpEditedCueSheet(mode: .full, rereadMetadata: false)
    }

    /// 同上,「重新读取全部标签」读得到。
    func testRereadAllTagsPicksUpEditedCueSheet() async throws {
        try await assertRescanPicksUpEditedCueSheet(mode: .full, rereadMetadata: true)
    }

    private func assertRescanPicksUpEditedCueSheet(
        mode: TVScanMode,
        rereadMetadata: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let album = try await makeCueAlbum(in: fixture, store: store, source: source)
        defer { try? FileManager.default.removeItem(at: album.folder) }
        let original = cueTracks(fixture, cuePath: album.cuePath)
        XCTAssertEqual(original.map(\.title), ["First", "Second", "Third"], file: file, line: line)
        fixture.library.updateLibraryReview(for: .song(original[1].id), rating: 3, comment: "keep me")

        // 发现第二轨曲名写错,只改 CUE;等一秒让修改时间确实变了。
        try await Task.sleep(for: .seconds(1.1))
        try cueSheet(secondTitle: "Second (Fixed)").write(to: album.folder.appendingPathComponent("Album.cue"))
        let dirs = mode == .incremental ? ["/\(album.folderName)"] : ["/"]
        let admitted = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: dirs,
                                           rereadMetadata: rereadMetadata, mode: mode)
        XCTAssertTrue(admitted, file: file, line: line)
        let rescanned = cueTracks(fixture, cuePath: album.cuePath)
        XCTAssertEqual(rescanned.map(\.title), ["First", "Second (Fixed)", "Third"], file: file, line: line)
        XCTAssertEqual(rescanned.map(\.id), original.map(\.id), file: file, line: line)
        XCTAssertEqual(fixture.library.libraryReview(for: .song(original[1].id))?.comment, "keep me",
                       file: file, line: line)
    }

    /// 单首手动匹配选错了候选:结果页给的艺术家、专辑、专辑艺术家、轨号、碟号对 CUE 分轨不生效,
    /// 曲名、年份、流派换掉,这一轨仍留在原专辑里。
    func testWrongManualMatchOnCueTrackKeepsItInTheAlbum() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let album = try await makeCueAlbum(in: fixture, store: store, source: source)
        defer { try? FileManager.default.removeItem(at: album.folder) }
        let original = cueTracks(fixture, cuePath: album.cuePath)
        let albumID = try XCTUnwrap(original[2].albumID)

        var catalog = ScrapeReviewCatalog()
        catalog.addText("Wrong Song", field: .title, source: "QA")
        catalog.addText("Wrong Artist", field: .artist, source: "QA")
        catalog.addText("Wrong Album", field: .album, source: "QA")
        catalog.addText("Wrong Album Artist", field: .albumArtist, source: "QA")
        catalog.addText("1987", field: .year, source: "QA")
        catalog.addText("7", field: .track, source: "QA")
        catalog.addText("2", field: .disc, source: "QA")
        catalog.addText("Polka", field: .genre, source: "QA")
        let settings = ScraperSettings.load()
        let request = settings.reviewFields(for: original[2], parts: .all)
        var draft = ScrapeReviewDraft(song: original[2], catalog: catalog, request: request, defaults: request)
        for field in ScrapeField.tags {
            draft.select(catalog.options[field]?.first?.id, for: field)
        }
        let applied = await store.metadataScraper.apply(draft, coverData: nil)
        XCTAssertTrue(applied)

        let tracks = cueTracks(fixture, cuePath: album.cuePath)
        XCTAssertEqual(tracks[2].title, "Wrong Song")
        XCTAssertEqual(tracks[2].year, 1987)
        XCTAssertEqual(tracks[2].artistName, original[2].artistName)
        XCTAssertEqual(tracks[2].albumTitle, original[2].albumTitle)
        XCTAssertEqual(tracks[2].albumArtistName, original[2].albumArtistName)
        XCTAssertEqual(tracks[2].trackNumber, original[2].trackNumber)
        XCTAssertEqual(tracks[2].discNumber, original[2].discNumber)
        XCTAssertEqual(Set(tracks.map(\.albumID)), [albumID])

        // 之后再全量扫描,用户挑的曲名照留,仍是同一张专辑。
        let full = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"], mode: .full)
        XCTAssertTrue(full)
        let rescanned = cueTracks(fixture, cuePath: album.cuePath)
        XCTAssertEqual(rescanned[2].title, "Wrong Song")
        XCTAssertEqual(Set(rescanned.map(\.albumID)), [albumID])
    }

    /// 手机、Mac 写进专辑文件夹 album.nfo 的评分、评论与红心:电视扫描后读回来(重装、换设备后的找回)。
    func testScanReadsRatingsCommentsAndLikesFromAlbumNFO() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        store.setSceneActiveForTesting(true)
        let source = try store.prepareTransferSource()
        let folderName = "TV NFO Marks QA \(UUID().uuidString)"
        let folder = TVLocalTransferSource.root.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try waveFixture(duration: 6).write(to: folder.appendingPathComponent("Album.wav"))
        try cueSheet(secondTitle: "Second").write(to: folder.appendingPathComponent("Album.cue"))
        try Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <album>
            <title>Sheet Album</title>
            <review>Intro kept by Kodi.</review>
            <primuse version="1">
                <albummark rating="5" ratingat="2026-11-20T10:00:00.000Z"></albummark>
                <track file="Album.wav" cue="2" title="Second" duration="2" rating="4" ratingat="2026-11-20T10:01:00.000Z" liked="true" likedat="2026-11-20T10:02:00.000Z" commentat="2026-11-20T10:03:00.000Z">
                    <comment>from the folder</comment>
                </track>
                <track file="Album.wav" cue="1" title="First" duration="300" rating="1" ratingat="2026-11-20T10:04:00.000Z"></track>
            </primuse>
        </album>
        """.utf8).write(to: folder.appendingPathComponent("album.nfo"))

        let scanned = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: ["/"])
        XCTAssertTrue(scanned)
        let tracks = cueTracks(fixture, cuePath: "/\(folderName)/Album.cue")
        XCTAssertEqual(tracks.count, 3)
        let first = tracks[0]
        let second = tracks[1]
        let albumID = try XCTUnwrap(second.albumID)

        // 读回放在扫描之后的后台维护里。
        let deadline = Date().addingTimeInterval(30)
        while fixture.library.libraryReview(for: .song(second.id)) == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(fixture.library.libraryReview(for: .song(second.id))?.rating, 4)
        XCTAssertEqual(fixture.library.libraryReview(for: .song(second.id))?.comment, "from the folder")
        XCTAssertTrue(fixture.library.isLiked(songID: second.id))
        XCTAssertEqual(fixture.library.libraryReview(for: .album(albumID))?.rating, 5)
        // 第一轨记的时长和这首差得远(文件换过),不认。
        XCTAssertNil(fixture.library.libraryReview(for: .song(first.id)))
    }

    /// 带 ID3 标签的 WAV(标签放在 `id3 ` 块里),与 TVMetadataParityTests 的写法一致。
    private func taggedWaveFixture(title: String, album: String) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> Data {
            var encoded = value.littleEndian
            return Swift.withUnsafeBytes(of: &encoded) { Data($0) }
        }
        func chunk(_ name: String, _ payload: Data) -> Data {
            var data = Data(name.utf8) + le(UInt32(payload.count)) + payload
            if payload.count % 2 != 0 { data.append(0) }
            return data
        }
        var tags = Data()
        for (id, value) in [("TIT2", title), ("TPE1", "Tagged Artist"), ("TALB", album)] {
            let payload = Data([0]) + Data(value.utf8)
            var size = UInt32(payload.count).bigEndian
            tags += Data(id.utf8) + Swift.withUnsafeBytes(of: &size) { Data($0) } + Data([0, 0]) + payload
        }
        let size = tags.count
        let tag = Data([0x49, 0x44, 0x33, 3, 0, 0, UInt8((size >> 21) & 127),
                        UInt8((size >> 14) & 127), UInt8((size >> 7) & 127), UInt8(size & 127)]) + tags
        let format = le(UInt16(1)) + le(UInt16(1)) + le(UInt32(8000)) + le(UInt32(16000))
            + le(UInt16(2)) + le(UInt16(16))
        let body = Data("WAVE".utf8) + chunk("fmt ", format) + chunk("id3 ", tag)
            + chunk("data", Data(repeating: 0, count: 1600))
        return Data("RIFF".utf8) + le(UInt32(body.count)) + body
    }

    func waveFixture(duration: TimeInterval = 0.1) -> Data {
        let samples = Data(repeating: 0, count: Int(8_000 * duration) * 2)
        var data = Data()
        func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
        func littleEndian<T: FixedWidthInteger>(_ value: T) {
            var encoded = value.littleEndian
            Swift.withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
        }
        ascii("RIFF")
        littleEndian(UInt32(36 + samples.count))
        ascii("WAVEfmt ")
        littleEndian(UInt32(16))
        littleEndian(UInt16(1))
        littleEndian(UInt16(1))
        littleEndian(UInt32(8_000))
        littleEndian(UInt32(16_000))
        littleEndian(UInt16(2))
        littleEndian(UInt16(16))
        ascii("data")
        littleEndian(UInt32(samples.count))
        data.append(samples)
        return data
    }
}
#endif
