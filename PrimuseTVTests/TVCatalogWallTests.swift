import Foundation
import Observation
import os
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

/// 电视专辑墙、艺人墙的目录路径(P3):目录可读时墙由目录排、按页物化,先后、分段与找回记住的那一张
/// 都和内存路径(`LibraryAlbumBrowseLayoutBuilder` / `LibraryArtistBrowseLayoutBuilder`)一样。
@MainActor
final class TVCatalogWallTests: XCTestCase {
    private struct Fixture {
        let library: MusicLibrary
        let store: TVStore
        let cleanup: () -> Void
    }

    private func makeFixture(distinctCollections: Bool = false) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCatalogWallTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVCatalogWallTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "tv-wall-source", name: "Fixture", type: .local)
        try sources.addDurably(source)
        let library = MusicLibrary(
            storageDirectory: directory,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let artists = ["周杰伦", "Beyond", "beyond", "陈奕迅", "Ólafur Arnalds", "", "AC/DC", "王菲"]
        let titles = ["晴天", "Love", "北京", "Zebra", "七里香", "apple", "10", "Ångström", "夜曲"]
        let songTitles = ["晴天", "love", "Love", "", "北京", "zebra", "七里香", "Apple", "10 Days", "Ångström", "夜曲"]
        var songs: [Song] = []
        for index in 0..<300 {
            let artist = distinctCollections ? "Artist \(index)" : artists[index % artists.count]
            let album = distinctCollections ? "Album \(index)" : titles[(index / 3) % titles.count] + " \(index / 9)"
            // 歌名有完全相同的(不同艺人)、只差大小写的、空的,看「歌曲」页的分段与先后。
            let title = songTitles[index % songTitles.count] + (index % 4 == 0 ? "" : " \(index % 5)")
            songs.append(Song(
                id: "tv-wall-\(index)", title: title, albumTitle: album,
                artistName: artist.isEmpty ? nil : artist, albumArtistName: artist.isEmpty ? nil : artist,
                trackNumber: index % 12 + 1, duration: 180, fileFormat: .flac,
                filePath: "/Music/\(artist)/\(album)/\(index).flac", sourceID: source.id,
                year: [nil, 1987, 2005, 2027, 87][index % 5]
            ))
        }
        library.addSongs(songs, affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.catalogHost?.revisions.isReadable, true)

        let store = TVStore(
            sourcesStore: sources, library: library, defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        return Fixture(library: library, store: store) {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testCatalogWallsMatchTheInMemoryLayouts() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let unknown = String(localized: "unknown_artist")
        for order in [LibraryAlbumBrowseOrder.artist, .title, .year] {
            await store.prepareAlbumBrowseLayout(order)
            let layout = try XCTUnwrap(store.albumBrowseLayout(order), "\(order)")
            XCTAssertTrue(layout.items.source.isEmpty, "\(order): the wall is served from the catalog")
            let expected = LibraryAlbumBrowseLayoutBuilder.layout(
                albums: library.visibleAlbums, order: order, unknownArtistName: unknown
            )
            XCTAssertEqual(layout.items.map(\.id), expected.items.map(\.id), "\(order): order")
            XCTAssertEqual(layout.sections, expected.sections, "\(order): sections")
            let remembered = try XCTUnwrap(expected.items.dropFirst(expected.items.count / 2).first)
            let position = expected.items.firstIndex { $0.id == remembered.id }
            XCTAssertEqual(layout.items.index(ofID: remembered.id, near: nil), position, "\(order): remembered card")
            XCTAssertEqual(layout.items.index(ofID: remembered.id, near: position), position)
        }

        await store.prepareArtistBrowseLayout(.allArtists)
        let artistLayout = try XCTUnwrap(store.artistBrowseLayout(.allArtists))
        XCTAssertTrue(artistLayout.items.source.isEmpty, "the artist wall is served from the catalog")
        let expectedArtists = LibraryArtistBrowseLayoutBuilder.layout(
            artists: library.visibleArtists, unknownArtistName: unknown
        )
        XCTAssertEqual(artistLayout.items.map(\.id), expectedArtists.items.map(\.id))
        XCTAssertEqual(artistLayout.sections, expectedArtists.sections)
        await library.stopCatalogMirror()
    }

    /// 「歌曲」页的目录路径:同一批歌、同样按标题读音的先后与分段(读音相同的几首之间目录按标题的
    /// 本地化先后、再按行号,同手机歌曲页);记住的那首找得回来;点歌时的队列就是整页的先后。
    func testCatalogSongsPageMatchesTheInMemoryLayout() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store

        await store.prepareSongBrowseLayout()
        let layout = try XCTUnwrap(store.songBrowseLayout())
        XCTAssertNotNil(layout.items.catalog, "the songs page is served from the catalog")
        XCTAssertTrue(layout.items.source.isEmpty)
        let expected = LibrarySongBrowseLayoutBuilder.layout(songs: library.musicSongs)
        let ids = Array(layout.items)
        XCTAssertEqual(ids.count, expected.items.count)
        XCTAssertEqual(Set(ids), Set(expected.items))
        XCTAssertEqual(layout.sections, expected.sections)
        let titleByID = Dictionary(uniqueKeysWithValues: library.musicSongs.map { ($0.id, $0.title) })
        func keys(_ ids: [String]) -> [LibraryCollationPolicy.Key] {
            ids.map { LibraryCollationPolicy.songTitleKey(for: titleByID[$0] ?? "") }
        }
        XCTAssertEqual(keys(ids), keys(expected.items), "same reading-key order")

        let remembered = expected.items[expected.items.count / 2]
        let position = try XCTUnwrap(layout.items.index(ofID: remembered, near: nil))
        XCTAssertEqual(layout.items[position], remembered)
        XCTAssertEqual(layout.items.index(ofID: remembered, near: position), position)
        XCTAssertNil(layout.items.index(ofID: "not-a-song", near: nil))

        let queue = await store.catalogSongsPageQueue()
        XCTAssertEqual(queue, ids, "tapping a song queues the whole page in its order")
        await library.stopCatalogMirror()
    }

    func testPlayerShelfPinsCollectionsOutsidePreviewWithinLimit() async throws {
        let fixture = try await makeFixture(distinctCollections: true)
        defer { fixture.cleanup() }
        let store = fixture.store
        let albums = store.albums
        let artists = store.artists
        let album = try XCTUnwrap(albums.dropFirst(120).first)
        let artist = try XCTUnwrap(artists.dropFirst(120).first)
        let context = TVPlayerShelfContext(albumID: album.id, artistIDs: [artist.id])

        XCTAssertEqual(
            context.items(for: .albums, store: store).map(\.id),
            ["a#\(album.id)"] + albums.prefix(119).map { "a#\($0.id)" }
        )
        XCTAssertEqual(
            context.items(for: .artists, store: store).map(\.id),
            ["r#\(artist.id)"] + artists.prefix(119).map { "r#\($0.id)" }
        )
        await fixture.library.stopCatalogMirror()
    }

    func testPlaylistPreviewSkipsHiddenMembersAcrossBatches() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVPlaylistPreview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let songs = (0..<260).map { index in
            Song(
                id: "preview-\(index)", title: "Track \(index)", fileFormat: .flac,
                filePath: "/Music/\(index).flac", sourceID: index < 140 ? "hidden" : "visible"
            )
        }
        library.addSongs(songs)
        await library.updateDisabledSourceIDsInBackground(["hidden"])
        await library.waitForPendingIndex()
        let playlist = library.createPlaylist(name: "Preview", songIDs: songs.map(\.id))
        let visibleIDs = songs.dropFirst(140).map(\.id)

        XCTAssertEqual(library.playlistSongs(playlist.id, limit: 25).map(\.id), Array(visibleIDs.prefix(25)))
        XCTAssertEqual(library.playlistSongs(playlist.id, limit: .max).map(\.id), visibleIDs)
        XCTAssertTrue(library.playlistSongs(playlist.id, limit: 0).isEmpty)
        await library.stopCatalogMirror()
    }

    func testTVStoreColdLaunchPreservesClassificationAndDoesNotIncrementGroupingGeneration() async throws {
        defer {
            SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
            SpokenWordStore.shared.updateFolderTopologies([:])
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCatalogColdLaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVCatalogColdLaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let sources = SourcesStore(storageDirectoryURL: directory)
        let smb = MusicSource(id: "tv-smb", name: "Living Room NAS", type: .smb)
        let nav = MusicSource(id: "tv-nav", name: "Navidrome", type: .navidrome)
        let abs = MusicSource(id: "tv-abs", name: "Audiobooks", type: .audiobookshelf)
        let disabled = MusicSource(id: "tv-off", name: "Disabled SMB", type: .smb, isEnabled: false)
        for source in [smb, nav, abs, disabled] { try sources.addDurably(source) }

        SpokenWordStore.shared.updateFolderTagSources(sources.allSources, pruningStaleTags: false)
        let generationBeforeColdLaunch: Int64
        do {
            let seed = MusicLibrary(
                disabledSourceIDs: ["tv-off"],
                storageDirectory: directory,
                deferredMaintenanceAllowed: { true },
                catalogMirroring: .enabled(startDelay: .zero)
            )
            seed.updateCatalogSourceNames(["tv-smb": "Living Room NAS", "tv-nav": "Navidrome", "tv-abs": "Audiobooks"])
            seed.addSongs([
                Song(id: "s-1", title: "Track 1", albumTitle: "A", artistName: "Artist", duration: 180,
                     fileFormat: .flac, filePath: "/Music/A/01.flac", sourceID: "tv-smb"),
                Song(id: "s-2", title: "Track 2", albumTitle: "A", artistName: "Artist", duration: 200,
                     fileFormat: .flac, filePath: "/Music/B/02.flac", sourceID: "tv-smb"),
                Song(id: "s-3", title: "Subsonic Song", albumTitle: "Nav", artistName: "Band", duration: 210,
                     fileFormat: .mp3, filePath: "/songs/3", sourceID: "tv-nav"),
                Song(id: "b-1", title: "Chapter 1", albumTitle: "Dune", artistName: "Reader", duration: 900,
                     fileFormat: .m4a, filePath: "/items/dune/01.m4b", sourceID: "tv-abs"),
            ], affectedSourceIDs: ["tv-smb", "tv-nav", "tv-abs"])
            guard case .success = await seed.persistNowAndWait() else {
                return XCTFail("Failed to persist TV seed library")
            }
            await seed.waitForCatalogMirror()
            let seedCatalog = try XCTUnwrap(seed.catalogHost?.mirror.readableCatalog)
            generationBeforeColdLaunch = try seedCatalog.groupingGeneration()
            await seed.stopCatalogMirror()
        }

        // Simulate cold start of TVStore where library == nil triggers prepareStartup -> publish(prepared).
        SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
        let coldSources = SourcesStore(storageDirectoryURL: directory)
        let store = TVStore(
            sourcesStore: coldSources,
            library: nil,
            libraryStorageDirectory: directory,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            snapshotRecovery: { false }
        )
        let ready = await store.library.whenReady(timeout: .seconds(5))
        XCTAssertTrue(ready)
        // Wait past SpokenWordStore's 600ms folder-tag reclassification debounce window.
        try await Task.sleep(for: .milliseconds(750))
        await store.library.waitForCatalogMirror()

        let host = try XCTUnwrap(store.library.catalogHost)
        let catalog = try XCTUnwrap(host.mirror.readableCatalog)
        XCTAssertEqual(try catalog.groupingGeneration(), generationBeforeColdLaunch)
        XCTAssertEqual(host.mirror.statistics.groupingRebuilds, 0)
        XCTAssertEqual(store.library.spokenWordSongIDs, ["b-1"])
        await store.library.stopCatalogMirror()
    }

    func testDecodedArtworkCacheInvalidatesAcrossRecreatedArtistPlaylistAndSongCards() {
        let cache = TVDecodedArtworkCache.shared
        cache.clear()
        let imgOld = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let imgNew = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }

        // Artist card #1 caches image under current global artist version tag.
        let v1 = cache.versionTag(artistID: "artist-1", songIDs: ["song-fallback"])
        let key1 = "artist:artist-1#v\(v1)@512"
        cache.store(imgOld, forKey: key1)
        XCTAssertNotNil(cache.image(forKey: key1))

        // Artist artwork update notification bumps global artist revision so leaving & reopening
        // (creating a brand-new card with fresh @State) cannot hit the stale entry.
        cache.handleArtworkNotification(
            Notification(name: .primuseArtworkDidCache, object: nil, userInfo: ["artistID": "artist-1"])
        )
        let v2 = cache.versionTag(artistID: "artist-1", songIDs: ["song-fallback"])
        let key2 = "artist:artist-1#v\(v2)@512"
        XCTAssertNotEqual(key2, key1)
        XCTAssertNil(cache.image(forKey: key2))
        cache.store(imgNew, forKey: key2)
        XCTAssertEqual(cache.image(forKey: key2)?.size, imgNew.size)

        // Fallback song invalidation also advances artist, song, and playlist version tags.
        let playlistV1 = cache.playlistVersionTag()
        let songV1 = cache.songVersionTag(songID: "song-fallback", coverRef: "ref-1")
        cache.handleArtworkNotification(
            Notification(name: .primuseArtworkDidInvalidate, object: "song-fallback")
        )
        XCTAssertNotEqual(cache.versionTag(artistID: "artist-1", songIDs: ["song-fallback"]), v2)
        XCTAssertNotEqual(cache.playlistVersionTag(), playlistV1)
        XCTAssertNotEqual(cache.songVersionTag(songID: "song-fallback", coverRef: "ref-1"), songV1)

        var menuBuilds = 0
        let deferred = TVDeferredMenuContent {
            menuBuilds += 1
            return Text("item")
        }
        XCTAssertEqual(menuBuilds, 0)
        _ = deferred.body
        XCTAssertEqual(menuBuilds, 1)
    }

    func testHomeLibraryMedleyEligibilityMatchesExactRuleForAppleMusicAndIneligibleTracks() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVMedleyEligibility-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVMedleyEligibility.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let sources = SourcesStore(storageDirectoryURL: directory)
        let appleSource = MusicSource(id: "apple-music-system", name: "Apple Music", type: .appleMusic)
        try sources.addDurably(appleSource)
        let library = MusicLibrary(
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        library.addSongs([
            Song(
                id: "am-1",
                title: "Apple Track",
                albumTitle: "AM Album",
                artistName: "AM Artist",
                duration: 200,
                fileFormat: .aac,
                filePath: "applemusic://am-1",
                sourceID: appleSource.id
            ),
        ], affectedSourceIDs: [appleSource.id])
        await library.waitForCatalogMirror()

        let store = TVStore(
            sourcesStore: sources,
            library: library,
            libraryStorageDirectory: directory,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            snapshotRecovery: { false }
        )

        // Apple Music system-player-only library: musicSongCount > 0, yet medley must stay disabled.
        XCTAssertEqual(store.musicSongCount, 1)
        XCTAssertFalse(store.canPlayMedley(songIDs: store.songIDs))
        let amOnlyEligible = await store.refreshLibraryMedleyEligibility()
        XCTAssertFalse(amOnlyEligible)

        // Add an enabled local source with only an ineligible standalone music video: still disabled.
        let localSource = MusicSource(id: "local-medley", name: "Local", type: .local)
        try sources.addDurably(localSource)
        library.addSongs([
            Song(
                id: "mv-1",
                title: "Music Video",
                albumTitle: "Videos",
                artistName: "Artist",
                duration: 210,
                fileFormat: .mp4,
                filePath: "/Music/mv-1.mp4",
                sourceID: localSource.id,
                mvPath: "/Music/mv-1.mp4"
            ),
        ], affectedSourceIDs: [localSource.id])
        await library.waitForCatalogMirror()
        XCTAssertFalse(store.canPlayMedley(songIDs: store.songIDs))
        let mvOnlyEligible = await store.refreshLibraryMedleyEligibility()
        XCTAssertFalse(mvOnlyEligible)

        // Add one eligible local audio track: off-main catalog check makes it eligible.
        library.addSongs([
            Song(
                id: "local-1",
                title: "Eligible Track",
                albumTitle: "Local Album",
                artistName: "Artist",
                duration: 195,
                fileFormat: .flac,
                filePath: "/Music/local-1.flac",
                sourceID: localSource.id
            ),
        ], affectedSourceIDs: [localSource.id])
        await library.waitForCatalogMirror()
        XCTAssertTrue(store.canPlayMedley(songIDs: store.songIDs))
        let localEligible = await store.refreshLibraryMedleyEligibility()
        XCTAssertTrue(localEligible)

        // Equal-count spoken-word classification swap invalidates cached medley eligibility.
        library.spokenWordSongIDs = ["mv-1"]
        let withMVSpoken = await store.refreshLibraryMedleyEligibility()
        XCTAssertTrue(withMVSpoken)
        library.spokenWordSongIDs = ["local-1"]
        let withLocalSpoken = await store.refreshLibraryMedleyEligibility()
        XCTAssertFalse(withLocalSpoken)

        await library.stopCatalogMirror()
    }

    func testDecodedArtworkCacheAndArtistFiltersHandleScrapeAndAlbumOverrides() {
        let cache = TVDecodedArtworkCache()
        let beforeSongIDs = cache.songDecodedKey(
            identity: "album:a1", songID: "s1", coverRef: "ref1",
            coverKey: "a1", override: .selectedSong("s2"), maxPixels: 200
        )
        cache.handleArtworkNotification(Notification(
            name: .primuseArtworkDidCache,
            object: nil,
            userInfo: ["songIDs": ["s1"]]
        ))
        let afterSongIDs = cache.songDecodedKey(
            identity: "album:a1", songID: "s1", coverRef: "ref1",
            coverKey: "a1", override: .selectedSong("s2"), maxPixels: 200
        )
        XCTAssertNotEqual(beforeSongIDs, afterSongIDs)

        cache.handleArtworkNotification(Notification(
            name: .primuseArtworkDidInvalidate,
            object: nil,
            userInfo: ["tokens": ["a1"]]
        ))
        let afterAlbumToken = cache.songDecodedKey(
            identity: "album:a1", songID: "s1", coverRef: "ref1",
            coverKey: "a1", override: .selectedSong("s2"), maxPixels: 200
        )
        XCTAssertNotEqual(afterSongIDs, afterAlbumToken)

        cache.handleArtworkNotification(Notification(
            name: .primuseArtworkDidCache,
            object: nil,
            userInfo: ["songID": "s2"]
        ))
        let afterOverrideSong = cache.songDecodedKey(
            identity: "album:a1", songID: "s1", coverRef: "ref1",
            coverKey: "a1", override: .selectedSong("s2"), maxPixels: 200
        )
        XCTAssertNotEqual(afterAlbumToken, afterOverrideSong)

        let batchNote = Notification(
            name: .primuseArtworkDidInvalidate,
            object: nil,
            userInfo: [ArtworkInvalidationBatch.userInfoKey: ArtworkInvalidationBatch(songIDs: ["s9"], references: ["a1"])]
        )
        cache.handleArtworkNotification(batchNote)
        let afterBatch = cache.songDecodedKey(
            identity: "album:a1", songID: "s1", coverRef: "ref1",
            coverKey: "a1", override: .selectedSong("s2"), maxPixels: 200
        )
        XCTAssertNotEqual(afterOverrideSong, afterBatch)

        XCTAssertTrue(TVArtistArtworkView.matchesArtworkNotification(
            Notification(name: .primuseArtworkDidCache, object: "fallback-1"),
            artistID: "art-1", reference: nil, fallbackSongID: "fallback-1", resolution: .automatic
        ))
        XCTAssertTrue(TVArtistArtworkView.matchesArtworkNotification(
            Notification(name: .primuseArtworkDidCache, object: nil, userInfo: ["songIDs": ["override-1"]]),
            artistID: "art-1", reference: nil, fallbackSongID: nil, resolution: .selectedSong("override-1")
        ))
        XCTAssertTrue(TVArtistArtworkView.matchesArtworkNotification(
            Notification(
                name: .primuseArtworkDidInvalidate,
                object: nil,
                userInfo: [ArtworkInvalidationBatch.userInfoKey: ArtworkInvalidationBatch(songIDs: [], references: ["upload-1"])]
            ),
            artistID: "art-1", reference: nil, fallbackSongID: nil, resolution: .uploaded("upload-1")
        ))
        XCTAssertFalse(TVArtistArtworkView.matchesArtworkNotification(
            Notification(name: .primuseArtworkDidCache, object: nil, userInfo: ["songIDs": ["unrelated"]]),
            artistID: "art-1", reference: nil, fallbackSongID: "fallback-1", resolution: .automatic
        ))
    }

    /// 一张专辑卡、一张艺人卡的 `body` 会把「借哪一首歌的封面」读很多遍(歌曲 id、封面引用、身份串、任务键……)。
    /// 以前每读一次就从目录取整张专辑(整个艺人)再比一遍,按读 `songID` / `coverRef` 的次数数,
    /// 一次求值约 20 次;现在同一个封面令牌下只取一次,热了以后是 0 次;挑出来的歌与不缓存的比较结果一样。
    func testArtworkSongIsResolvedOncePerTokenForAlbumAndArtistCards() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let albumID = try XCTUnwrap(library.visibleAlbums.first?.id)
        let artistID = try XCTUnwrap(library.visibleArtists.first?.id)
        let memo = ArtworkSongResolutionMemo.shared
        let evaluationsPerBody = 20

        #if DEBUG
        let before = memo.resolutionCount
        #endif
        let albumReads = (0..<evaluationsPerBody).map { _ in library.memoizedScopedPreferredArtworkSong(forAlbumID: albumID) }
        let artistReads = (0..<evaluationsPerBody).map { _ in library.memoizedScopedPreferredArtworkSong(forArtistID: artistID) }
        #if DEBUG
        XCTAssertLessThanOrEqual(memo.resolutionCount - before, 2, "one resolution per card per invalidation token")
        let warm = memo.resolutionCount
        _ = library.memoizedScopedPreferredArtworkSong(forAlbumID: albumID)
        _ = library.memoizedScopedPreferredArtworkSong(forArtistID: artistID)
        XCTAssertEqual(memo.resolutionCount, warm, "a warm memo resolves nothing")
        #endif

        let expectedAlbum = library.scopedPreferredArtworkSong(forAlbumID: albumID)
        let expectedArtist = library.scopedPreferredArtworkSong(forArtistID: artistID)
        XCTAssertNotNil(expectedAlbum)
        XCTAssertTrue(albumReads.allSatisfy { $0?.id == expectedAlbum?.id && $0?.coverArtFileName == expectedAlbum?.coverArtFileName })
        XCTAssertTrue(artistReads.allSatisfy { $0?.id == expectedArtist?.id && $0?.coverArtFileName == expectedArtist?.coverArtFileName })
        await library.stopCatalogMirror()
    }

    /// 备忘只在封面令牌变了、歌曲模型换代、换了曲库时重算,有上限。
    func testArtworkSongMemoInvalidatesOnTokenGenerationAndLibrary() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let memo = ArtworkSongResolutionMemo()
        let key = MusicLibrary.ArtworkLookupKey.album("memo-album")
        var resolutions = 0
        func read(revision: Int, generation: UInt64) {
            _ = memo.song(for: key, revision: revision, generation: generation, library: library) {
                resolutions += 1
                return nil
            }
        }
        read(revision: 1, generation: 1)
        read(revision: 1, generation: 1)
        XCTAssertEqual(resolutions, 1, "same token, same answer, even when the answer is nil")
        read(revision: 2, generation: 1)
        XCTAssertEqual(resolutions, 2, "the album's own token changed")
        read(revision: 2, generation: 2)
        XCTAssertEqual(resolutions, 3, "the song model was released or reloaded")
        for index in 0..<(ArtworkSongResolutionMemo.capacity + 10) {
            _ = memo.song(for: .album("bulk-\(index)"), revision: 0, generation: 2, library: library) { nil }
        }
        XCTAssertLessThanOrEqual(memo.entryCount, ArtworkSongResolutionMemo.capacity)
        await library.stopCatalogMirror()
    }

    /// 一个目录答案落地,只重绘读了它的视图:别的答案的读者不被牵动(以前所有读者共用一个修订号)。
    func testCatalogLookupFillOnlyInvalidatesItsOwnReaders() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let lookups = fixture.store.catalogLookups
        func settle<T>(_ read: () -> T?) async throws {
            for _ in 0..<250 {
                if read() != nil { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("the lookup never landed")
        }
        try await settle { lookups.presence() }
        let presenceReaderInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = lookups.presence()
        } onChange: {
            presenceReaderInvalidated.withLock { $0 = true }
        }
        try await settle { lookups.totalMusicDuration() }
        XCTAssertFalse(
            presenceReaderInvalidated.withLock { $0 }, "filling another answer must not re-evaluate this reader"
        )
        await fixture.library.stopCatalogMirror()
    }
}
