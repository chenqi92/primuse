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

    private func makeFixture(distinctCollections: Bool = false, withDisabledSource: Bool = false) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVCatalogWallTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVCatalogWallTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "tv-wall-source", name: "Fixture", type: .local)
        try sources.addDurably(source)
        let disabled = MusicSource(id: "tv-wall-disabled", name: "Disabled", type: .local, isEnabled: false)
        if withDisabledSource { try sources.addDurably(disabled) }
        let library = MusicLibrary(
            disabledSourceIDs: withDisabledSource ? [disabled.id] : [],
            storageDirectory: directory,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let artists = ["陈试声", "Testora", "testora", "林小测", "Ólöf Testdóttir", "", "AC/DC", "王样例"]
        let titles = ["某首歌", "Love", "北京", "Zebra", "灯塔", "apple", "10", "Ångström", "晚风"]
        let songTitles = ["某首歌", "love", "Love", "", "北京", "zebra", "灯塔", "Apple", "10 Days", "Ångström", "晚风"]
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
                genre: ["Rock", "Pop", "Jazz; Blues", nil][index % 4],
                year: [nil, 1987, 2005, 2027, 87][index % 5]
            ))
        }
        library.addSongs(songs, affectedSourceIDs: [source.id])
        if withDisabledSource {
            let hidden = (0..<12).map { index in
                Song(id: "tv-wall-disabled-\(index)", title: "Hidden \(index)", albumTitle: "Hidden album",
                     artistName: "Hidden artist", albumArtistName: "Hidden artist", trackNumber: index + 1,
                     duration: 90, fileFormat: .flac, filePath: "/Hidden/\(index).flac", sourceID: disabled.id)
            }
            library.addSongs(hidden, affectedSourceIDs: [disabled.id])
        }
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

        let albumItems = await context.items(for: .albums, store: store)
        let artistItems = await context.items(for: .artists, store: store)
        XCTAssertEqual(
            albumItems.map(\.id),
            ["a#\(album.id)"] + albums.prefix(119).map { "a#\($0.id)" }
        )
        XCTAssertEqual(
            artistItems.map(\.id),
            ["r#\(artist.id)"] + artists.prefix(119).map { "r#\($0.id)" }
        )
        let expected = fixture.library.artistSongs(artist.id)
        let rows = await store.artistSongsOffTheMain(artist.id)
        let songs = try XCTUnwrap(rows)
        XCTAssertEqual(songs.map(\.id), expected.map(\.id))
        let artistAlbums = await context.items(for: .artistAlbums, store: store)
        XCTAssertEqual(artistAlbums.map(\.id), expected.compactMap(\.albumID).map { "a#\($0)" })
        let shelves = await store.artistAlbumShelves(for: artist, songs: songs)
        XCTAssertEqual(shelves?.albumCount, 1)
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
                Song(id: "b-1", title: "Chapter 1", albumTitle: "Sample Chronicle", artistName: "Reader", duration: 900,
                     fileFormat: .m4a, filePath: "/items/sample-chronicle/01.m4b", sourceID: "tv-abs"),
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
        let coldAlbum = await memo.songOffTheMain(for: .album(albumID), library: library)
        let coldArtist = await memo.songOffTheMain(for: .artist(artistID), library: library)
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
        XCTAssertEqual(coldAlbum?.id, expectedAlbum?.id)
        XCTAssertEqual(coldArtist?.id, expectedArtist?.id)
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
        // 夹具建好之后目录还可能落几笔维护提交(分组、索引),每一笔都让所有答案换代,那种重画是该有的。
        // 等目录安静下来,再看「别的答案落地」这一件事。
        let host = try XCTUnwrap(fixture.library.catalogHost)
        var generation = host.revisions.songs
        var quietSince = ContinuousClock.now
        let giveUp = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now - quietSince < .milliseconds(400), ContinuousClock.now < giveUp {
            try await Task.sleep(for: .milliseconds(40))
            if host.revisions.songs != generation {
                generation = host.revisions.songs
                quietSince = ContinuousClock.now
            }
        }
        try await settle { lookups.presence() }
        let presenceReaderInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = lookups.presence()
        } onChange: {
            presenceReaderInvalidated.withLock { $0 = true }
        }
        try await settle { lookups.totalMusicDuration() }
        try XCTSkipIf(host.revisions.songs != generation, "the catalog moved during the check; every answer is refreshed then")
        XCTAssertFalse(
            presenceReaderInvalidated.withLock { $0 }, "filling another answer must not re-evaluate this reader"
        )
        await fixture.library.stopCatalogMirror()
    }
}

// MARK: - 换页首帧不在主线程做目录读(T3)

extension TVCatalogWallTests {
    func testBrowseListsKeyPolicySeparatesTokenAndDatabaseRevisions() {
        var reads = 0
        let token = TVCatalogBrowseListsKey.key(usesToken: true, songsToken: 7, databaseRevision: { reads += 1; return 3 })
        XCTAssertEqual(reads, 0, "the token path does not touch the database")
        XCTAssertLessThan(token, -1, "a token key never equals a database revision (>= 0) or the failure marker (-1)")
        XCTAssertNotEqual(token, TVCatalogBrowseListsKey.key(usesToken: true, songsToken: 8, databaseRevision: { nil }))
        XCTAssertEqual(TVCatalogBrowseListsKey.key(usesToken: false, songsToken: 7, databaseRevision: { 3 }), 3)
        XCTAssertEqual(TVCatalogBrowseListsKey.key(usesToken: false, songsToken: 7, databaseRevision: { nil }), -1)
    }

    /// 令牌路径下,目录每次提交之后整库列表都跟着变(同旧的逐次读修订号)。
    func testBrowseListsFollowCatalogCommitsThroughTheToken() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store
        let host = try XCTUnwrap(library.catalogHost)
        XCTAssertTrue(host.revisions.isReadable && host.isAuthoritativeReady, "this fixture uses the token path")
        let before = (songs: store.songs.count, albums: store.albums.count, artists: store.artists.count)
        XCTAssertEqual(before.songs, 300)
        let token = host.revisions.songs

        let added = (0..<6).map { index in
            Song(id: "tv-wall-extra-\(index)", title: "Extra \(index)", albumTitle: "Extra album \(index)",
                 artistName: "Extra artist \(index)", albumArtistName: "Extra artist \(index)",
                 trackNumber: 1, duration: 100, fileFormat: .flac, filePath: "/Extra/\(index).flac",
                 sourceID: "tv-wall-source")
        }
        // 只是添几首:不按「这个源的完整结果」剪掉原有的三百首。
        library.addSongs(added, affectedSourceIDs: ["tv-wall-source"], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        XCTAssertNotEqual(host.revisions.songs, token, "a commit moves the token")
        XCTAssertEqual(store.songs.count, before.songs + 6)
        XCTAssertEqual(store.albums.count, before.albums + 6)
        XCTAssertEqual(store.artists.count, before.artists + 6)
        XCTAssertEqual(store.catalogBrowseListsRevision(for: try XCTUnwrap(store.caughtUpCatalog)), -2 - Int64(host.revisions.songs))
        await library.stopCatalogMirror()
    }

    /// 设置页的三个数:目录可读时用计数,和整库列表的长度一样(含一个停用源的歌)。
    func testSettingsLibraryCountsEqualTheListLengths() async throws {
        let fixture = try await makeFixture(withDisabledSource: true)
        defer { fixture.cleanup() }
        let store = fixture.store
        XCTAssertNotNil(store.caughtUpCatalog)
        let counts = store.libraryCounts
        XCTAssertEqual(counts.songs, store.songs.count)
        XCTAssertEqual(counts.albums, store.albums.count)
        XCTAssertEqual(counts.artists, store.artists.count)
        XCTAssertEqual(counts.songs, 300, "the disabled source's songs are not counted")
        await fixture.library.stopCatalogMirror()
    }

    /// 流派:主线程外读到的列表与同步版逐字段相同(含代表歌曲);读失败保持上一次的内容。
    func testGenreLoadMatchesTheSynchronousListAndKeepsTheLastAnswerOnFailure() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let expected = library.catalogGenres()
        XCTAssertGreaterThanOrEqual(expected.count, 3)
        XCTAssertTrue(expected.contains { !$0.representativeSongIDs.isEmpty })
        let loaded = try await library.loadCatalogGenres()
        XCTAssertEqual(loaded, expected)
        XCTAssertEqual(loaded.map(\.representativeSongIDs), expected.map(\.representativeSongIDs))

        let cache = TVGenreShelfCache()
        let store = fixture.store
        let firstLoaded = await cache.refresh(load: { try await library.loadCatalogGenres() }, preview: { store.song($0) })
        XCTAssertTrue(firstLoaded)
        let first = try XCTUnwrap(cache.last)
        XCTAssertEqual(first.genres, expected)
        XCTAssertTrue(first.previews.values.contains { !$0.isEmpty })
        XCTAssertTrue(first.previews.values.allSatisfy { $0.count <= 3 })

        struct Unreadable: Error {}
        let failedLoad = await cache.refresh(load: { throw Unreadable() }, preview: { store.song($0) })
        XCTAssertFalse(failedLoad, "a failed load reports it, so the page asks again instead of waiting forever")
        XCTAssertEqual(cache.last?.genres, expected, "a failed load keeps the last good answer")
        let emptyLoaded = await cache.refresh(load: { [] }, preview: { _ in nil })
        XCTAssertTrue(emptyLoaded)
        XCTAssertEqual(cache.last?.genres.count, 0, "a successful empty answer is an answer")
        await library.stopCatalogMirror()
    }

    /// 封面故事一次算出的值与旧的逐属性规则一致。
    func testHeroSnapshotMatchesThePerPropertyRules() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let snap = TVHomeHeroSnapshot.make(store: store)
        XCTAssertEqual(snap.content, .album)
        let candidate = try XCTUnwrap(snap.candidateAlbum)
        XCTAssertEqual(snap.heroAlbum?.id, candidate.id)
        XCTAssertEqual(snap.hero.id, candidate.id)
        XCTAssertNil(snap.heroSong)
        XCTAssertEqual(snap.candidateSongIDs, store.songIDs(forAlbum: candidate.id))
        XCTAssertFalse(snap.candidateSongIDs.isEmpty)
        XCTAssertEqual(snap.totalSongCount, store.songs.count)
        let facts = snap.facts(store: store)
        XCTAssertTrue(facts.contains(PMString("ext.tv.songsCount", snap.candidateSongIDs.count)))
        await fixture.library.stopCatalogMirror()
    }

    /// 首页一排专辑落到这一版目录上的答案(在主线程外读,等它落地)。
    private func landedRow(
        _ row: TVHomeAlbumRow, library: MusicLibrary, includingExternalSongs: Bool = false
    ) async throws -> TVHomeAlbumRow.Answer {
        let host = try XCTUnwrap(library.catalogHost)
        for _ in 0..<500 {
            if case .answered(let answer) = row.lookup(library: library, includingExternalSongs: includingExternalSongs),
               answer.token.songs == host.revisions.songs, answer.token.includesExternal == includingExternalSongs {
                return answer
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the home row never landed")
        throw CancellationError()
    }

    /// 「最近添加」:冷启动第一份也在主线程外读(没到之前是「在读」,不同步读),读到的与同步读的一样;
    /// 目录变了先给上一份,新的落地再换。
    func testRecentlyAddedAsyncAnswerMatchesTheSynchronousRead() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let row = TVHomeAlbumRow(.recentlyAdded)
        XCTAssertEqual(row.lookup(library: library), .pending, "cold start: no synchronous read")
        let first = try await landedRow(row, library: library)
        let synchronous = library.recentlyAddedAlbums(limit: 12, includingExternalSongs: false).map(\.id)
        XCTAssertFalse(synchronous.isEmpty)
        XCTAssertEqual(first.albums.map(\.id), synchronous)

        let added = Song(id: "tv-wall-newest", title: "Newest", albumTitle: "Newest album", artistName: "New",
                         albumArtistName: "New", trackNumber: 1, duration: 100, fileFormat: .flac,
                         filePath: "/New/1.flac", sourceID: "tv-wall-source", dateAdded: Date().addingTimeInterval(86_400))
        library.addSongs([added], affectedSourceIDs: ["tv-wall-source"], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let fresh = library.recentlyAddedAlbums(limit: 12, includingExternalSongs: false).map(\.id)
        XCTAssertNotEqual(fresh, synchronous)
        guard case .answered(let stale) = row.lookup(library: library) else {
            return XCTFail("a catalog change keeps the last answer instead of going back to reading")
        }
        XCTAssertEqual(stale.albums.map(\.id), synchronous, "the last answer until the new one lands")
        let landed = try await landedRow(row, library: library)
        XCTAssertEqual(landed.albums.map(\.id), fresh)
        await library.stopCatalogMirror()
    }

    func testLookupsGiveNoPreviousAnswerOnAColdStart() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let answer: [Album]? = fixture.store.catalogLookups.answerWhileRefreshing(.likedAlbums)
        XCTAssertNil(answer, "nothing was answered yet: the caller keeps its synchronous read")
        await fixture.library.stopCatalogMirror()
    }

    func testAlbumWallAndRecommendationsShortCircuitWhenCatalogUnchanged() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let store = fixture.store

        await store.prepareAlbumBrowseLayout(.artist)
        let settledRevision = store.browseLayoutRevision
        await store.prepareAlbumBrowseLayout(.artist)
        XCTAssertEqual(store.browseLayoutRevision, settledRevision, "unchanged catalog must not rebuild album wall on tab return")

        TVRecommendationCandidatesCache.shared.clear()
        let first = await store.recommendationCandidates(limit: 8)
        XCTAssertFalse(first.isEmpty)
        let second = await store.recommendationCandidates(limit: 8)
        XCTAssertEqual(second.map(\.id), first.map(\.id))

        // 首页「最近添加」在主线程外读:落地以后与同步读的一样。
        _ = try await landedRow(store.homeLibrarySummaryCache.recentlyAddedRow, library: fixture.library)
        let homeAdded = store.recentlyAddedAlbumsForHome(includingExternalSongs: false)
        XCTAssertFalse(homeAdded.isEmpty)
        XCTAssertEqual(homeAdded.map(\.id), store.recentlyAddedAlbums(includingExternalSongs: false).map(\.id))

        await fixture.library.stopCatalogMirror()
    }

    func testArtworkOwnerResolutionCachesResolvedSongDoesNotCacheUnavailableAndFastSearchFindsArtist() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let library = fixture.library
        let store = fixture.store

        let song = Song(
            id: "tv-artwork-owner-song",
            title: "Dawn of Azeroth",
            albumTitle: "Soundtrack 2020",
            artistName: "Jason Hayes",
            albumArtistName: "Jason Hayes",
            trackNumber: 1,
            discNumber: 1,
            duration: 215,
            fileFormat: .flac,
            filePath: "/Music/Jason Hayes/Dawn.flac",
            sourceID: "tv-wall-source",
            coverArtFileName: "cover-ref-jason"
        )
        library.addSongs([song], affectedSourceIDs: ["tv-wall-source"], pruneMissingSongs: false)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)

        let albumID = try XCTUnwrap(library.song(id: song.id)?.albumID)
        let key = MusicLibrary.ArtworkLookupKey.album(albumID)

        // Before resolution, synchronous memo peek reports .unavailable rather than false nil.
        guard case .unavailable = TVAlbumArtworkSongs.cachedPreferredSongResolution(forAlbumID: albumID, in: library) else {
            return XCTFail("Expected cold memo before resolving album artwork owner")
        }

        let resolved = await ArtworkSongResolutionMemo.shared.songResolutionOffTheMain(for: key, library: library)
        guard case .resolved(let preferred) = resolved else {
            return XCTFail("Expected resolved preferred song for album artwork owner")
        }
        XCTAssertEqual(preferred?.id, song.id)
        guard case .resolved(let memoized) = TVAlbumArtworkSongs.cachedPreferredSongResolution(forAlbumID: albumID, in: library) else {
            return XCTFail("Expected synchronous memo hit after resolving album artwork owner")
        }
        XCTAssertEqual(memoized?.id, song.id)

        // Cancelling the task keeps the memo untouched and never records a false nil entry.
        let cancelledMemo = ArtworkSongResolutionMemo()
        let cancelledTask = Task {
            await cancelledMemo.resolveWithRetries(
                for: key,
                revision: library.artworkLookupToken(for: key).revision + 1,
                library: library
            )
        }
        cancelledTask.cancel()
        if case .resolved = await cancelledTask.value {
            XCTFail("Stale revision / cancelled resolution must return .unavailable")
        }
        XCTAssertEqual(cancelledMemo.entryCount, 0)

        // Fast SQLite literal search returns exact artist + album + song immediately.
        let search = await store.searchResults("Jason Hayes")
        XCTAssertEqual(search.artists.map(\.name), ["Jason Hayes"])
        XCTAssertEqual(search.albums.map(\.id), [albumID])
        XCTAssertEqual(search.songs.map(\.song.id), [song.id])

        await library.stopCatalogMirror()
    }

    /// 由测试决定什么时候答的读。
    @MainActor
    private final class HeldReads {
        private var waiting: [String: CheckedContinuation<[String]?, Never>] = [:]
        var answered: [String] = []
        var count = 0

        func read(_ name: String) async -> [String]? { await withCheckedContinuation { waiting[name] = $0 } }
        func read(answeringAt turn: Int) -> [String]? { count += 1; return count == turn ? ["late"] : nil }

        func answer(_ name: String) async {
            for _ in 0..<500 where waiting[name] == nil { try? await Task.sleep(for: .milliseconds(2)) }
            waiting.removeValue(forKey: name)?.resume(returning: [name])
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 卡片按下才读歌:只有最后按的那一下、而且还停在那一页时才算数,迟到的不开播也不打开页面。
    func testLateAnswerCountsOnlyForTheLatestTapOnThePageStillInFront() async throws {
        let pages = TVPlayerPresentationCenter(), reads = HeldReads(), album = UUID()
        pages.pushHost(UUID())
        let shelf = TVTapRead(pages: pages), wall = TVTapRead(pages: pages)
        func tap(_ page: TVTapRead, _ name: String) { page.start { await reads.read(name) } then: { reads.answered += $0 } }
        tap(shelf, "first")
        tap(shelf, "second")
        tap(wall, "third")
        for name in ["second", "first"] { await reads.answer(name) }
        XCTAssertEqual(reads.answered, [], "another tap replaced them, on this page or on another one")
        await reads.answer("third")
        XCTAssertEqual(reads.answered, ["third"])
        tap(wall, "left")
        wall.cancel()
        await reads.answer("left")
        tap(wall, "covered")
        pages.pushHost(album)
        await reads.answer("covered")
        XCTAssertEqual(reads.answered, ["third"], "the page was left, or another page covers it")
        tap(wall, "uncovered")
        pages.popHost(album)
        await reads.answer("uncovered")
        XCTAssertEqual(reads.answered, ["third", "uncovered"], "a page closing underneath the tap changes nothing")
        tap(wall, "player")
        pages.present()
        await reads.answer("player")
        tap(shelf, "in player")
        await reads.answer("in player")
        XCTAssertEqual(reads.answered, ["third", "uncovered", "in player"])
    }

    func testTapKeepsTryingBrieflyAndNeverTakesNoAnswerForNoSongs() async throws {
        let log = HeldReads()
        let slot = TVTapRead(pages: TVPlayerPresentationCenter(), tries: 4, delay: { _ in .milliseconds(1) })
        slot.start { log.read(answeringAt: 3) } then: { log.answered += $0 }
        for _ in 0..<500 where log.answered.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(log.answered, ["late"])
        XCTAssertEqual(log.count, 3)
        slot.start { log.read(answeringAt: 0) } then: { log.answered += $0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(log.count, 7, "it stops asking")
        XCTAssertEqual(log.answered, ["late"], "and stays on the page without calling it empty")
        XCTAssertEqual((1...6).map(TVTapRead.pace), [250, 500, 1000, 2000, 2000, 2000].map { Duration.milliseconds($0) })
    }

    /// 流派、整库的歌在主线程外读:与同步读的同一份,超过 5,000 首也不截断;停用的源、本机移除的不在里面;
    /// 目录答不了是 nil。等的时候离开了就不开播。
    func testTappedCollectionsReadTheSameSongsOffTheMainAndPlayOnlyWhileStillWanted() async throws {
        let fixture = try await makeFixture(withDisabledSource: true)
        defer { fixture.cleanup() }
        let library = fixture.library, store = fixture.store
        library.addSongs((0..<5460).map { index in
            Song(id: "drift-\(index)", title: "Paper Tide \(index)", albumTitle: "Low Water", artistName: "Mira Vale",
                 duration: 180, fileFormat: .flac, filePath: "/Drift/\(index).flac",
                 sourceID: index % 26 == 25 ? "tv-wall-disabled" : "tv-wall-source", genre: "Drift")
        }, affectedSourceIDs: ["tv-wall-source", "tv-wall-disabled"])
        await library.waitForCatalogMirror()
        let genres = try await library.loadCatalogGenres()
        for genre in genres where genre.name != "Drift" {
            let ids = await library.genreSongIDsOffTheMain(genre.id)
            XCTAssertEqual(ids, library.genreSongs(genre.id).map(\.id), genre.name)
        }
        let everything = await library.visibleMusicIDsOffTheMain()
        XCTAssertEqual(everything, store.songIDs)
        let drift = try XCTUnwrap(genres.first { $0.name == "Drift" }).id
        XCTAssertEqual(library.genreSongs(drift).count, 5000)
        store.sourcesStore.setEnabledOnThisDevice("tv-wall-source", false)
        library.updateDisabledSourceIDs(["tv-wall-source", "tv-wall-disabled"])
        let disabled = await library.visibleIDsOffTheMain(["drift-0", "drift-1"])
        XCTAssertEqual(disabled, [], "the source was turned off a moment ago")
        store.sourcesStore.setEnabledOnThisDevice("tv-wall-source", true)
        library.updateDisabledSourceIDs(["tv-wall-disabled"])
        await library.waitForCatalogMirror()
        let removed = try XCTUnwrap(library.song(id: "drift-3"))
        _ = try library.removeSongsFromThisDevice([removed])
        let expected = (0..<5460).filter { $0 % 26 != 25 && $0 != 3 }.map { "drift-\($0)" }
        let ids = await library.genreSongIDsOffTheMain(drift)
        XCTAssertEqual(ids, expected)
        let host = try XCTUnwrap(library.catalogHost)
        host.mirror.setReadable(false)
        for _ in 0..<500 where host.revisions.isReadable { try await Task.sleep(for: .milliseconds(10)) }
        host.revisions.setReadable(true)
        let unanswered = await library.genreSongIDsOffTheMain(drift)
        XCTAssertNil(unanswered, "a catalogue that cannot answer is not an empty genre")

        var started = 0
        let slot = TVTapRead(pages: TVPlayerPresentationCenter(), tries: 1000, delay: { _ in .milliseconds(5) })
        slot.play(expected, in: store, shuffled: false, startingAt: "drift-5100") { started += 1 }
        slot.cancel()
        slot.playAll(in: store, shuffled: false) { started += 1 }
        try await Task.sleep(for: .milliseconds(100))
        slot.cancel()
        host.mirror.setReadable(true)
        for _ in 0..<500 where !host.revisions.isReadable { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(started, 0)
        XCTAssertNil(store.currentSongID, "the page was left before the catalogue answered")
        slot.play(expected, in: store, shuffled: false, startingAt: "drift-5100") { started += 1 }
        for _ in 0..<1000 where started == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(started, 1)
        XCTAssertEqual(store.currentSongID, "drift-5100")
        store.pausePlayback()
        store.engine.stop()
        await library.stopCatalogMirror()
    }
}
