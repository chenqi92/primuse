import CryptoKit
import Foundation
import Observation
import os
import PrimuseKit
import XCTest
import SwiftUI
@testable import Primuse

@MainActor
final class PlayerSidebarNavigationTests: XCTestCase {
    func testDuoPlayerSidebarOpensSearchAndAppSettings() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.contains("iPhone Duo") == true,
                          "Requires the iPhone Duo vertical player sidebar")
        let player = AppServices.shared.playerService
        let originalSong = player.currentSong
        let defaults = UserDefaults.standard
        let keys = [AppNavigationMode.storageKey, "primuse.navigation.selectedTab.v1", AppTabConfiguration.storageKey]
        let originalValues = keys.map { defaults.object(forKey: $0) }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow))
        defer {
            window.endEditing(true)
            NotificationCenter.default.post(name: .primuseDebugMinimizeNowPlaying, object: nil)
            player.currentSong = originalSong
            for (key, value) in zip(keys, originalValues) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(0, forKey: AppTabConfiguration.storageKey)
        player.currentSong = Song(id: "sidebar-navigation-fixture", title: "Paper Lanterns", artistName: "Fixture",
                                  duration: 180, fileFormat: .mp3, filePath: "/sidebar-fixture.mp3", sourceID: "fixture")
        try await Task.sleep(for: .seconds(1))
        for mode in [AppNavigationMode.standard, .minimal] {
            defaults.set(mode.rawValue, forKey: AppNavigationMode.storageKey)
            defaults.set(0, forKey: "primuse.navigation.selectedTab.v1")
            try await Task.sleep(for: .milliseconds(500))
            for (identifier, tab) in [("player.sidebar.search", 2), ("player.sidebar.settings", 3)] {
                NotificationCenter.default.post(name: .primuseRequestShowNowPlaying, object: nil)
                try await Task.sleep(for: .seconds(2))
                window.layoutIfNeeded()
                let elements = accessibilityObjects(in: window)
                let button = try XCTUnwrap(elements.first {
                    $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                        && ($0.value(forKey: "accessibilityIdentifier") as? String) == identifier
                }, "Missing \(identifier); elements: \(elements.compactMap { $0.accessibilityLabel })")
                XCTAssertTrue(window.convert(window.bounds, to: nil).contains(button.accessibilityFrame),
                              "The player sidebar button must remain inside the display")
                if tab == 2 {
                    let attachment = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    })
                    attachment.name = "Duo player sidebar \(mode.rawValue)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                XCTAssertTrue(button.accessibilityActivate())
                try await Task.sleep(for: .seconds(1))
                XCTAssertEqual(defaults.integer(forKey: "primuse.navigation.selectedTab.v1"), tab,
                               "The player shortcut must select the App's destination")
                window.endEditing(true)
            }
        }
    }

    private func accessibilityObjects(in root: NSObject) -> [NSObject] {
        var result: [NSObject] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            result.append(object)
            let count = object.accessibilityElementCount()
            if count > 0, count < 500 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                }
            }
            if let view = object as? UIView {
                for child in view.subviews where !child.isHidden && child.alpha > 0 { visit(child) }
            }
        }
        visit(root)
        return result
    }
}

final class LibraryDisplayConfigurationTests: XCTestCase {
    @MainActor
    func testRescanPreservesInferredAlbumIdentityUntilGroupingInputsChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root)
        let songs = ["李荣浩", "李荣浩", "李荣浩 & 张惠妹"].enumerated().map { index, artist in
            Song(id: "\(index)", title: "Track \(index)", albumTitle: "纵横四海",
                 artistName: artist, albumArtistName: artist, duration: 180,
                 fileFormat: .mp3, filePath: "\(index).mp3", sourceID: "server")
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        let before = try XCTUnwrap(library.storedSong(id: "2"))
        XCTAssertEqual(library.albums.count, 1)
        var scanned = before
        MusicLibrary.fillDerivedIDs(&scanned)
        XCTAssertNotEqual(scanned.albumID, before.albumID)
        XCTAssertTrue(library.matchesStoredSong(scanned))

        scanned.serverPlayCount = 9
        library.addSongs([scanned], notifyRemovals: false, pruneMissingSongs: false,
                         mergeServerCatalogRows: true)
        XCTAssertEqual(library.storedSong(id: "2")?.albumID, before.albumID)
        await library.waitForPendingIndex()
        XCTAssertEqual(library.visibleSong(id: "2")?.serverPlayCount, 9)
        XCTAssertEqual(library.albums.count, 1)

        scanned.albumTitle = "Another Album"
        XCTAssertFalse(library.matchesStoredSong(scanned))
        library.addSongs([scanned], notifyRemovals: false, pruneMissingSongs: false,
                         mergeServerCatalogRows: true)
        await library.waitForPendingIndex()
        XCTAssertNotEqual(library.storedSong(id: "2")?.albumID, before.albumID)
        XCTAssertEqual(library.albums.count, 2)
        _ = await library.persistNowAndWait()
    }

    @MainActor
    func testCacheWriterKeepsOnlyLatestWaitingSnapshotAndCanRestartAfterFlush() async {
        let writer = CoalescedLibraryCacheWriter()
        let started = expectation(description: "First cache write started")
        let gate = AsyncStream<Void>.makeStream()
        let writes = OSAllocatedUnfairLock(initialState: [Int]())
        writer.schedule {
            writes.withLock { $0.append(1) }
            started.fulfill()
            for await _ in gate.stream { break }
        }
        await fulfillment(of: [started], timeout: 2)
        for generation in 2...20 {
            writer.schedule { writes.withLock { $0.append(generation) } }
        }
        XCTAssertEqual(writes.withLock { $0 }, [1])
        gate.continuation.yield()
        gate.continuation.finish()
        await writer.flush()
        XCTAssertEqual(writes.withLock { $0 }, [1, 20])
        writer.schedule { writes.withLock { $0.append(21) } }
        await writer.flush()
        XCTAssertEqual(writes.withLock { $0 }, [1, 20, 21])
    }

    func testTabSelectionPreservesEveryVisibleTab() {
        for tab in 0...3 {
            XCTAssertEqual(AppTabSelectionPolicy.resolve(tab), tab)
        }
    }

    func testUnknownTabSelectionRestoresHome() {
        for storedValue in [Int.min, -1, 4, 100, Int.max] {
            XCTAssertEqual(AppTabSelectionPolicy.resolve(storedValue), 0)
        }
    }

    func testTabVisibilityKeepsEveryNonemptyCombinationAndRestoresSelection() {
        for mask in 0..<15 {
            let configuration = AppTabConfiguration(hiddenMask: mask)
            let visible = AppNavigationTab.allCases.filter { mask & (1 << $0.rawValue) == 0 }
            XCTAssertEqual(configuration.visibleTabs, visible)
            for selection in -1...4 {
                let restored = configuration.selection(for: selection)
                XCTAssertTrue(visible.contains { $0.rawValue == restored })
                if visible.contains(where: { $0.rawValue == selection }) {
                    XCTAssertEqual(restored, selection)
                } else {
                    XCTAssertEqual(restored, visible.first?.rawValue)
                }
            }
        }
    }

    func testTabVisibilityCannotHideLastDestinationAndCanRestoreEveryTab() {
        for remaining in AppNavigationTab.allCases {
            var configuration = AppTabConfiguration()
            for tab in AppNavigationTab.allCases where tab != remaining {
                configuration.setVisible(false, for: tab)
            }
            configuration.setVisible(false, for: remaining)
            XCTAssertEqual(configuration.visibleTabs, [remaining])
            let saved = AppTabConfiguration(hiddenMask: configuration.hiddenMask)
            XCTAssertEqual(saved, configuration)
            for tab in AppNavigationTab.allCases { configuration.setVisible(true, for: tab) }
            XCTAssertEqual(configuration, AppTabConfiguration())
        }
    }

    func testInvalidTabVisibilityRecoversToReachableHome() {
        for mask in [15, -1, Int.max] {
            let configuration = AppTabConfiguration(hiddenMask: mask)
            XCTAssertEqual(configuration.visibleTabs, [.home])
            XCTAssertEqual(configuration.selection(for: 3), 0)
        }
        XCTAssertEqual(AppTabConfiguration(hiddenMask: 16), AppTabConfiguration())
    }

    func testAlbumGridOrderFollowsTheTVWallAndKeepsOnlyOfferedOrders() {
        XCTAssertEqual(AlbumGridOrder.resolved("artist"), .artist)
        XCTAssertEqual(AlbumGridOrder.resolved("liked"), AlbumGridOrder.defaultOrder)
        XCTAssertEqual(AlbumGridOrder.resolved(""), AlbumGridOrder.defaultOrder)
        #if os(iOS)
        XCTAssertEqual(AlbumGridOrder.resolved("songCount"), .title, "曲目数只在 Mac 上提供")
        #endif

        let albums = [
            Album(id: "a", title: "Zebra", artistName: "Beyond", year: 1993, songCount: 10),
            Album(id: "b", title: "北京故事", artistName: "崔健", year: 1994, songCount: 8),
            Album(id: "c", title: "Apple", artistName: "崔健", year: 1989, songCount: 12),
            Album(id: "d", title: "海阔天空", artistName: "Beyond", year: 1991, songCount: 3),
        ]
        func order(_ order: AlbumGridOrder) -> [String] {
            AlbumGridOrder.sorted(albums, order: order, songs: [], unknownArtistName: "未知艺术家").map(\.id)
        }
        // 中文按拼音和拉丁字母交错：Beyond、崔健各自归集，同一位按年份从早到晚。
        XCTAssertEqual(order(.artist), ["d", "a", "c", "b"])
        XCTAssertEqual(order(.title), ["c", "b", "d", "a"])
        XCTAssertEqual(order(.year), ["b", "a", "d", "c"])
        XCTAssertEqual(order(.songCount), ["c", "a", "b", "d"])

        let request = AlbumGridOrderRequest(order: .title, albums: albums)
        XCTAssertTrue(request.matches(albums))
        XCTAssertFalse(AlbumGridOrderRequest(order: .artist, albums: albums) == request)
        var republished = albums
        republished[0].title = "Zebra II"
        XCTAssertFalse(request.matches(republished), "曲库发布的新数组不能认成已经排好的那份")
    }

    func testAlbumFilteringCombinesOverridesFavoritesAndSearchWithoutChangingOrder() throws {
        let albums = [
            Album(id: "studio", title: "Studio", artistName: "Singer", year: 2025),
            Album(id: "live", title: "Concert", artistName: "Singer", year: 2026, songCount: 12),
            Album(id: "one-track-live", title: "Encore", artistName: "Singer", year: 2026, songCount: 1),
            Album(id: "single", title: "First - Single", artistName: "Singer", year: 2026),
        ]
        var categories = AlbumReleaseMetadataIndex()
        categories.prepare(albums: albums)
        var favorites = LibraryFavoriteLedger()
        _ = favorites.set(kind: .album, albumTitle: "Concert", artistName: "Singer", liked: true, at: Date())
        _ = favorites.set(kind: .album, albumTitle: "Encore", artistName: "Singer", liked: true, at: Date())
        let request = AlbumGridFilterRequest(
            order: AlbumGridOrderRequest(order: .title, albums: albums), query: "2026", category: .live,
            likedOnly: true, hidesSingleSongAlbums: true,
            favoritesRevision: 1, categoryRevision: 1, membershipRevision: 1, overrideRevision: 1
        )
        let result = try XCTUnwrap(request.filter(
            albums, categories: categories, overrides: ["live": [.live], "one-track-live": [.live]], favorites: favorites,
            unknownArtistName: "Unknown"
        ))
        XCTAssertEqual(result.map(\.id), ["live"])
        XCTAssertNil(request.filter(albums, categories: categories, overrides: [:], favorites: favorites,
                                    unknownArtistName: "Unknown", isCancelled: { true }))
        XCTAssertTrue(try XCTUnwrap(request.filter(
            albums, categories: categories, overrides: [:], favorites: favorites, unknownArtistName: "Unknown"
        )).isEmpty, "Removing a manual category must remove its old matches")
    }

    func testSingleSongAlbumFilterUsesLibraryTrackCountAndCanBeTurnedOff() throws {
        let albums = [
            Album(id: "partial", title: "Studio Album", songCount: 1),
            Album(id: "ep", title: "Two Tracks - Single", songCount: 2),
            Album(id: "full", title: "Full Album", songCount: 12),
            Album(id: "unknown", title: "Unknown Track Count", songCount: 0),
        ]
        func filtered(_ albums: [Album], hidesSingleSongAlbums: Bool) throws -> [String] {
            let request = AlbumGridFilterRequest(
                order: AlbumGridOrderRequest(order: .title, albums: albums), query: "", category: nil,
                likedOnly: false, hidesSingleSongAlbums: hidesSingleSongAlbums,
                favoritesRevision: 0, categoryRevision: 0, membershipRevision: 0, overrideRevision: 0
            )
            return try XCTUnwrap(request.filter(
                albums, categories: nil, overrides: [:], favorites: LibraryFavoriteLedger(),
                unknownArtistName: "Unknown"
            )).map(\.id)
        }
        XCTAssertEqual(try filtered(albums, hidesSingleSongAlbums: false), albums.map(\.id))
        XCTAssertEqual(try filtered(albums, hidesSingleSongAlbums: true), ["ep", "full", "unknown"])
        XCTAssertEqual(try filtered([albums[0]], hidesSingleSongAlbums: true), [])
        XCTAssertEqual(try filtered([], hidesSingleSongAlbums: true), [])
        var updated = albums
        updated[0].songCount = 2
        updated[1].songCount = 1
        XCTAssertEqual(try filtered(updated, hidesSingleSongAlbums: true), ["partial", "full", "unknown"])
        XCTAssertEqual(try filtered(albums, hidesSingleSongAlbums: false), albums.map(\.id))
    }

    @MainActor
    func testAlbumFilterCacheInvalidatesForSameCountMetadataAndPreferenceChanges() {
        let albums = [Album(id: "a", title: "First")]
        func request(_ source: [Album], query: String = "", category: AlbumReleaseCategory? = nil,
                     hidesSingleSongAlbums: Bool = false, favorites: Int = 0, categories: UInt64 = 0,
                     membership: UInt64 = 0, overrides: Int = 0) -> AlbumGridFilterRequest {
            AlbumGridFilterRequest(order: AlbumGridOrderRequest(order: .title, albums: source), query: query,
                                   category: category, likedOnly: favorites > 0,
                                   hidesSingleSongAlbums: hidesSingleSongAlbums, favoritesRevision: favorites,
                                   categoryRevision: categories, membershipRevision: membership, overrideRevision: overrides)
        }
        let cache = AlbumGridFilterCache()
        let original = request(albums)
        cache.store(AlbumGridFilteredAlbums(request: original, source: albums, albums: albums))
        XCTAssertEqual(cache.entry(for: original)?.albums.map(\.id), ["a"])
        var edited = albums
        edited[0].title = "Second"
        var trackCountChanged = albums
        trackCountChanged[0].songCount = 1
        for changed in [request(edited), request(albums, query: "Second"), request(albums, category: .live),
                        request(albums, hidesSingleSongAlbums: true), request(trackCountChanged),
                        request(albums, favorites: 1), request(albums, categories: 1),
                        request(albums, membership: 1), request(albums, overrides: 1)] {
            XCTAssertNil(cache.entry(for: changed))
        }
    }

    func testPendingEntriesResolveExactIDsWithoutMetadataAndDiscardCancelledMatches() {
        let song = Song(id: "returned", title: "Renamed", duration: 0, fileFormat: .flac,
                        filePath: "/fnmusic/tracks/remote.flac", sourceID: "server")
        let former = PlaylistPendingEntry(title: "", artists: [], formerSongID: "returned")
        let server = PlaylistPendingEntry(title: "", artists: [], externalID: "remote", serverSourceID: "server")
        let missing = PlaylistPendingEntry(title: "", artists: [], externalID: "absent", serverSourceID: "server")
        let entries = [former.id: former, server.id: server, missing.id: missing]
        let result = MusicLibrary.matchPendingEntries(entries, against: [song], keyCache: nil)
        XCTAssertEqual(result.resolved, [former.id: song.id, server.id: song.id])
        XCTAssertTrue(MusicLibrary.matchPendingEntries(entries, against: [song], keyCache: nil,
                                                       isCancelled: { true }).resolved.isEmpty)
        let fuzzy = PlaylistPendingEntry(title: "Title", artists: ["Singer"], duration: 180)
        let songs = (0..<512).map { index in
            Song(id: "song-\(index)", title: "Title", artistName: "Singer", duration: 180,
                 fileFormat: .flac, filePath: "/\(index).flac", sourceID: "local")
        }
        var checkpoints = 0
        let cancelled = MusicLibrary.matchPendingEntries([fuzzy.id: fuzzy], against: songs, keyCache: nil) {
            checkpoints += 1
            return checkpoints >= 3
        }
        XCTAssertTrue(cancelled.resolved.isEmpty)
        XCTAssertTrue(cancelled.suggestions.isEmpty)
    }

    func testPendingTitleSubsetPreservesMatchingOrderVersionsAndAmbiguity() {
        let tracks = [
            ExternalPlaylistTrack(title: "後來", artists: ["歌手"], duration: 180),
            ExternalPlaylistTrack(title: "Singer - Another", artists: [], duration: 190),
            ExternalPlaylistTrack(title: "Later (Live)", artists: ["Singer"], duration: 180)
        ]
        var songs = (0..<2_000).map {
            Song(id: "unrelated-\($0)", title: "Unrelated \($0)", artistName: "Other",
                 duration: 180, fileFormat: .flac, filePath: "/\($0)", sourceID: "local")
        }
        for (index, title) in ["后来", "後來", "Another", "Singer", "Later (Live)", "Later"].enumerated() {
            songs.append(Song(id: "match-\(index)", title: title,
                              artistName: index < 2 ? "歌手" : "Singer", duration: index == 2 ? 190 : 180,
                              fileFormat: .flac, filePath: "/match-\(index)", sourceID: "local"))
        }
        let full = PlaylistEntryMatcher(songs: songs)
        let subset = PlaylistEntryMatcher(songs: songs, matching: tracks.flatMap(\.matchSubjects))
        for track in tracks {
            let expected = full.matchImportedTrack(track)
            let actual = subset.matchImportedTrack(track)
            XCTAssertEqual(actual.confident.map(\.id), expected.confident.map(\.id))
            XCTAssertEqual(actual.probable.map(\.id), expected.probable.map(\.id))
        }
        let entry = PlaylistPendingEntry(title: "後來", artists: ["歌手"], duration: 180,
                                         externalID: "absent", serverSourceID: "server")
        XCTAssertNil(subset.matchServerEntry(entry), "Ambiguous cross-source copies must remain unresolved")
        XCTAssertTrue(PlaylistEntryMatcher(songs: songs, matching: tracks.flatMap(\.matchSubjects),
                                           isCancelled: { true }).matchImportedTrack(tracks[0]).probable.isEmpty)
    }

    @MainActor
    func testIncompleteImportProbeReadsStoredRowsBeforeVisibleIndexCatchesUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ImportDurationProbe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root)
        let ready = Song(id: "ready", title: "Ready", duration: 180, fileFormat: .flac,
                         filePath: "/ready.flac", sourceID: "local")
        let pending = Song(id: "pending", title: "Pending", duration: 0, fileFormat: .flac,
                           filePath: "/pending.flac", sourceID: "local")
        library.addSongs([ready, pending])
        let incomplete = await library.sourceHasIncompleteDurations("local")
        let absent = await library.sourceHasIncompleteDurations("other")
        XCTAssertTrue(incomplete)
        XCTAssertFalse(absent)
        library.addSongs([ready], affectedSourceIDs: ["local"])
        let complete = await library.sourceHasIncompleteDurations("local")
        XCTAssertFalse(complete)
        _ = await library.persistNowAndWait()
    }

    @MainActor
    func testBackgroundSourceVisibilityDiscardsCancelledAndSupersededRequests() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceVisibility-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root)
        library.addSongs([Song(id: "song", title: "Song", fileFormat: .flac,
                               filePath: "/song.flac", sourceID: "source")])
        await library.waitForPendingIndex()
        let cancelled = Task { await library.updateDisabledSourceIDsInBackground(["source"]) }
        cancelled.cancel()
        await cancelled.value
        XCTAssertTrue(library.disabledSourceIDs.isEmpty)
        XCTAssertEqual(library.visibleSongs.map(\.id), ["song"])

        var started = false
        let first = Task { @MainActor in
            started = true
            await library.updateDisabledSourceIDsInBackground(["source"])
        }
        while !started { await Task.yield() }
        await library.updateDisabledSourceIDsInBackground([])
        await first.value
        XCTAssertTrue(library.disabledSourceIDs.isEmpty)
        XCTAssertEqual(library.visibleSongs.map(\.id), ["song"])
        _ = await library.persistNowAndWait()
    }

    @MainActor
    func testBackgroundSourceVisibilityKeepsSongsChangedDuringPreparation() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceVisibilityMutation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root)
        var song = Song(id: "kept", title: "Before", fileFormat: .flac,
                        filePath: "/kept.flac", sourceID: "kept-source")
        library.addSongs([song, Song(id: "hidden", title: "Hidden", fileFormat: .flac,
                                    filePath: "/hidden.flac", sourceID: "hidden-source")])
        await library.waitForPendingIndex()
        var started = false
        let update = Task { @MainActor in
            started = true
            await library.updateDisabledSourceIDsInBackground(["hidden-source"])
        }
        while !started { await Task.yield() }
        song.title = "After"
        library.addSongs([song], pruneMissingSongs: false)
        await update.value
        await library.waitForPendingIndex()
        XCTAssertEqual(library.disabledSourceIDs, ["hidden-source"])
        XCTAssertEqual(library.visibleSongs.map(\.id), ["kept"])
        XCTAssertEqual(library.visibleSongs.first?.title, "After")
        _ = await library.persistNowAndWait()
    }

    func testAppleMusicFolderSnapshotKeepsOrderVisibilityAndUnfiledSongsOffMainActor() async {
        let source = AppleMusicLibraryIdentity.sourceID
        let songs = ["one", "two", "three"].map {
            Song(id: $0, title: $0, fileFormat: .mp3, filePath: "/\($0)", sourceID: source)
        } + [Song(id: "other", title: "Other", fileFormat: .mp3, filePath: "/other", sourceID: "local")]
        let snapshot = MusicLibrary.AppleMusicFolderSnapshot(
            enabled: true, includesLibrarySongs: true,
            userMirrors: [Playlist(id: "z", name: "Z"), Playlist(id: "a", name: "A")],
            playlistSongIDs: [AppleMusicLibraryIdentity.systemPlaylistID: ["two", "two", "missing"],
                              "z": ["one", "other"], "a": ["one", "one"]]
        )
        let collections = await Task.detached { snapshot.collections(availableSongs: songs) }.value
        XCTAssertEqual(collections.map(\.identity), [AppleMusicLibraryIdentity.systemPlaylistID, "a", "z", AppleMusicLibraryIdentity.notInPlaylistCollectionID])
        XCTAssertEqual(collections.map(\.songIDs), [["two", "one", "three"], ["one"], ["one"], ["two", "three"]])
        let disabled = MusicLibrary.AppleMusicFolderSnapshot(enabled: false, includesLibrarySongs: true,
                                                           userMirrors: snapshot.userMirrors, playlistSongIDs: snapshot.playlistSongIDs)
        XCTAssertTrue(disabled.collections(availableSongs: songs).isEmpty)
    }

    func testPlaylistMatchingCacheInvalidatesWhenArtistFieldsOrDurationChange() {
        let cache = PlaylistEntryMatchKeyCache()
        var song = Song(id: "cached", title: "Song", artistName: "Original", duration: 180,
                        fileFormat: .flac, filePath: "/song.flac", sourceID: "local")
        let original = cache.key(for: song)
        XCTAssertEqual(original, cache.key(for: song))
        song.sourceArtistNames = ["Guest"]
        XCTAssertNotEqual(cache.key(for: song).artistTokens, original.artistTokens)
        song.sourceArtistNames = nil
        song.artistName = nil
        song.albumArtistName = "Album Artist"
        XCTAssertEqual(cache.key(for: song), ExternalTrackMatchPolicy.Key(PlaylistEntryMatcher.subject(of: song)))
        song.duration = 200
        XCTAssertEqual(cache.key(for: song).duration, 200)
    }

    func testHomeAndListeningStatsKeepTheSameHistoricalCounts() {
        let calendar = ListeningCalendar.make(locale: Locale(identifier: "zh_CN"), timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
        let start = PlayHistoryStore.Range.week.statisticsStartDate(now: now, calendar: calendar)
        XCTAssertEqual(start, HomeListeningPeriod.week.interval(now: now, calendar: calendar).start)
        XCTAssertEqual(calendar.component(.day, from: start), 31)
        let monthStart = PlayHistoryStore.Range.month.statisticsStartDate(now: now, calendar: calendar)
        let recentStart = PlayHistoryStore.Range.month.startDate(now: now, calendar: calendar)
        XCTAssertEqual(calendar.component(.day, from: monthStart), 1)
        XCTAssertEqual(calendar.dateComponents([.day], from: recentStart, to: now).day, 30)
        let entries: [PlayHistoryStore.Entry] = (0..<3).map { offset in
            PlayHistoryStore.Entry(songID: offset < 2 ? "archived" : "available", songTitle: offset < 2 ? "历史歌曲" : "当前歌曲",
                                   artistName: "歌手", albumTitle: "专辑", playedAt: start.addingTimeInterval(Double(offset + 1) * 3_600),
                                   listenedSec: 120, sourceID: "source")
        }
        let home = HomeListeningRanking.ranks(events: entries.map(\.listeningEvent), songs: [:], folders: nil,
                                              period: .week, category: .songs, now: now, calendar: calendar)
        let stats = PlayHistoryStore.rankedItems(from: entries, category: .songs, limit: 20)
        XCTAssertEqual(home.map(\.title), stats.map(\.title))
        XCTAssertEqual(home.map(\.playCount), [2, 1])
        XCTAssertEqual(stats.map(\.playCount), [2, 1])
        let summary = PlayHistoryStore.summary(for: entries, calendar: calendar)
        XCTAssertEqual(summary.totalPlays, 3)
        XCTAssertEqual(summary.totalSec, 360)
        XCTAssertEqual(summary.uniqueSongs, 2)
    }

    func testHomeDiscoverySectionsMigrateWithoutReorderingExistingSections() {
        let original: [HomeSectionKind] = [.stats, .playlists, .continueListening, .quickAccess]
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(original))
        XCTAssertEqual(decoded.filter { original.contains($0) }, original)
        // 原本钉在最上面的「接着听」「在听的书」纳入排序后仍在最前,新的「有声书」「播客更新」跟在后面;
        // 「开始听」「情景推荐专辑」依次紧跟在「接着听」后面。
        XCTAssertEqual(
            Array(decoded.prefix(6)),
            [.continueSpaces, .startListening, .albumPick, .booksInProgress, .audiobooks, .podcasts]
        )
        XCTAssertEqual(Array(decoded.dropFirst(6).prefix(4)), [.stats, .playlists, .folders, .listeningRanking])
        XCTAssertEqual(Set(decoded).count, decoded.count)
        XCTAssertEqual(Set(decoded), Set(HomeSectionKind.allCases))
    }

    func testHomeDiscoveryCustomizedPositionsSurviveRoundTrip() {
        let original: [HomeSectionKind] = [.listeningRanking, .stats, .folders, .playlists]
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(original))
        let introduced: Set<HomeSectionKind> = [.continueSpaces, .startListening, .albumPick, .booksInProgress, .audiobooks, .podcasts]
        XCTAssertEqual(Array(decoded.filter { !introduced.contains($0) }.prefix(original.count)), original)
        XCTAssertEqual(HomeSectionConfiguration.decode(""), HomeSectionConfiguration.defaultOrder)
    }

    func testPodcastsJoinBesideAudiobooksInAStoredOrder() {
        let stored = HomeSectionConfiguration.defaultOrder.filter { $0 != .podcasts }
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(stored))
        let audiobooks = try? XCTUnwrap(decoded.firstIndex(of: .audiobooks))
        XCTAssertEqual(decoded.firstIndex(of: .podcasts), audiobooks.map { $0 + 1 })
        XCTAssertEqual(Set(decoded), Set(HomeSectionKind.allCases))
    }

    func testRecentlyAddedSongsJoinBesideRecentlyAddedAlbumsInAStoredOrder() {
        let stored = HomeSectionConfiguration.defaultOrder.filter { $0 != .recentlyAddedSongs }
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(stored))
        let albums = try? XCTUnwrap(decoded.firstIndex(of: .recentlyAdded))
        XCTAssertEqual(decoded.firstIndex(of: .recentlyAddedSongs), albums.map { $0 + 1 })
        XCTAssertEqual(Set(decoded), Set(HomeSectionKind.allCases))
    }

    func testStartListeningJoinsRightAfterContinueSpacesInAStoredOrder() {
        let stored: [HomeSectionKind] = [.forYou, .continueSpaces, .albumPick, .continueListening]
            + HomeSectionConfiguration.defaultOrder.filter {
                ![.forYou, .continueSpaces, .albumPick, .continueListening, .startListening].contains($0)
            }
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(stored))
        XCTAssertEqual(Array(decoded.prefix(5)), [.forYou, .continueSpaces, .startListening, .albumPick, .continueListening])
        XCTAssertEqual(Set(decoded), Set(HomeSectionKind.allCases))
        XCTAssertEqual(
            Array(HomeSectionConfiguration.defaultOrder.prefix(3)),
            [.continueSpaces, .startListening, .albumPick]
        )
    }

    func testListeningSpaceSectionsKeepTheirPlaceOnceStored() {
        let leading: [HomeSectionKind] = [.stats, .audiobooks, .radio, .continueSpaces, .booksInProgress]
        let original = leading + HomeSectionConfiguration.defaultOrder.filter { !leading.contains($0) }
        let decoded = HomeSectionConfiguration.decode(HomeSectionConfiguration.encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(Set(decoded), Set(HomeSectionKind.allCases))
    }

    func testFreshLibraryStartsWithTheCollectionAndHidesRecommendations() {
        XCTAssertEqual(
            LibraryDisplayConfiguration.decodeSectionOrder(""),
            LibraryDisplayConfiguration.defaultSectionOrder
        )
        XCTAssertEqual(
            Array(LibraryDisplayConfiguration.defaultSectionOrder.prefix(9)),
            [.favorites, .songs, .musicVideos, .albums, .artists, .genres, .folders, .releaseDate, .playlists]
        )
        let visible = LibraryDisplayConfiguration.visibleSections(orderRawValue: "", hiddenRawValue: "")
        XCTAssertFalse(visible.contains(.recommendations))
        XCTAssertFalse(visible.contains(.statistics))
        XCTAssertFalse(visible.contains(.podcasts))
        // 环境音默认收着,第一次识别到内容时才亮出来。
        XCTAssertFalse(visible.contains(.ambient))
        XCTAssertTrue(visible.contains(.releaseDate))
        XCTAssertEqual(visible.first, .favorites)
    }

    func testExistingCustomOrderKeepsItsShapeWhenNewSectionsAreIntroduced() {
        let oldOrder: [LibrarySection] = [.albums, .songs, .artists, .playlists, .radio]
        let rawValue = LibraryDisplayConfiguration.encodeSectionOrder(oldOrder)

        XCTAssertEqual(
            LibraryDisplayConfiguration.decodeSectionOrder(rawValue),
            [.favorites, .albums, .songs, .musicVideos, .artists, .genres, .folders, .releaseDate, .playlists, .radio,
             .spokenWord, .podcasts, .ambient, .recommendations, .statistics]
        )
    }

    func testStoredVisibilityWinsOverTheNewDefaults() {
        // Someone who had already chosen what to hide keeps recommendations and statistics.
        let stored = LibraryDisplayConfiguration.encodeHiddenSections([.favorites])
        let visible = LibraryDisplayConfiguration.visibleSections(orderRawValue: "", hiddenRawValue: stored)
        XCTAssertTrue(visible.contains(.recommendations))
        XCTAssertTrue(visible.contains(.statistics))
        XCTAssertFalse(visible.contains(.favorites))
        // The upgrade writes "[]" for people who only rearranged: everything stays.
        XCTAssertEqual(
            LibraryDisplayConfiguration.visibleSections(orderRawValue: "", hiddenRawValue: "[]").count,
            LibrarySection.allCases.count
        )
        // A stored value from a newer build with an unknown section keeps the rest.
        XCTAssertEqual(
            LibraryDisplayConfiguration.decodeHiddenSections(#"["radio","someFutureSection"]"#),
            [.radio]
        )
    }

    func testStoredSectionsRemainUnique() {
        let rawValue = LibraryDisplayConfiguration.encodeSectionOrder([
            .songs, .songs, .recommendations, .radio,
        ])
        let decoded = LibraryDisplayConfiguration.decodeSectionOrder(rawValue)

        XCTAssertEqual(Set(decoded), Set(LibrarySection.allCases))
        XCTAssertEqual(decoded.count, LibrarySection.allCases.count)
    }

    func testSongInfoSupportsMediumAndLargeDetents() {
        XCTAssertEqual(
            SongInfoPresentationConfiguration.detents,
            Set([PresentationDetent.medium, .large])
        )
    }

    func testNavigationModeDefaultsToStandardForMissingOrInvalidValues() {
        XCTAssertEqual(AppNavigationMode.resolve(""), .standard)
        XCTAssertEqual(AppNavigationMode.resolve("future-mode"), .standard)
        XCTAssertEqual(AppNavigationMode.resolve(AppNavigationMode.minimal.rawValue), .minimal)
    }

    func testStandardRootLayoutsRemainWidthAdaptiveOnPad() {
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .standard, usesRegularWidth: false, allowsSidebar: true),
            .standardTabs
        )
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .standard, usesRegularWidth: true, allowsSidebar: true),
            .standardSidebar
        )
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .minimal, usesRegularWidth: false, allowsSidebar: true),
            .minimal
        )
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .minimal, usesRegularWidth: true, allowsSidebar: true),
            .minimal
        )
    }

    func testPhoneKeepsTabsWhenWidthBecomesRegular() {
        // iPhone Duo 展开、大屏 iPhone 横屏都是 regular 宽度，根布局不能跟着换。
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .standard, usesRegularWidth: true, allowsSidebar: false),
            .standardTabs
        )
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .standard, usesRegularWidth: false, allowsSidebar: false),
            .standardTabs
        )
        XCTAssertEqual(
            AppNavigationLayoutPolicy.rootLayout(mode: .minimal, usesRegularWidth: true, allowsSidebar: false),
            .minimal
        )
    }

    func testBottomChromeHasOneOwnerDuringBatchSelection() {
        XCTAssertEqual(
            AppNavigationChromePolicy.bottomChromeOwner(
                mode: .standard,
                batchSelectionActive: false
            ),
            .systemTabBar
        )
        XCTAssertEqual(
            AppNavigationChromePolicy.bottomChromeOwner(
                mode: .standard,
                batchSelectionActive: true
            ),
            .batchSelection
        )
        XCTAssertEqual(
            AppNavigationChromePolicy.bottomChromeOwner(
                mode: .minimal,
                batchSelectionActive: false
            ),
            .minimalNavigation
        )
        XCTAssertEqual(
            AppNavigationChromePolicy.bottomChromeOwner(
                mode: .minimal,
                batchSelectionActive: true
            ),
            .batchSelection
        )

        XCTAssertFalse(
            AppNavigationChromePolicy.hidesSystemTabBar(
                mode: .standard,
                batchSelectionActive: false
            )
        )
        XCTAssertTrue(
            AppNavigationChromePolicy.hidesSystemTabBar(
                mode: .standard,
                batchSelectionActive: true
            )
        )
        XCTAssertTrue(
            AppNavigationChromePolicy.hidesSystemTabBar(
                mode: .minimal,
                batchSelectionActive: false
            )
        )
    }

    func testMinimalMusicSectionsLeaveRadioAndSpokenToTheirOwnTabs() {
        XCTAssertEqual(
            MinimalNavigationPolicy.musicSections(
                visibleSections: [.songs, .radio, .albums, .spokenWord, .podcasts, .playlists]
            ),
            [.songs, .albums, .playlists]
        )
        XCTAssertEqual(MinimalNavigationPolicy.musicSections(visibleSections: []), [])
    }

    func testMinimalSpokenTabListsBooksAndPodcasts() {
        XCTAssertEqual(
            MinimalNavigationPolicy.spokenSections(
                visibleSections: [.songs, .spokenWord],
                hasPodcastShows: false
            ),
            [.spokenWord]
        )
        // 播客在资料库里收着，订了节目照样出现。
        XCTAssertEqual(
            MinimalNavigationPolicy.spokenSections(
                visibleSections: [.songs, .spokenWord],
                hasPodcastShows: true
            ),
            [.spokenWord, .podcasts]
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.spokenSections(visibleSections: [.songs], hasPodcastShows: false),
            []
        )
    }

    func testMinimalTopTabsFollowWhatTheLibraryOffers() {
        XCTAssertEqual(
            MinimalNavigationPolicy.topTabs(
                configuration: .decode(""),
                visibleSections: [.songs, .radio],
                spokenSections: [.spokenWord]
            ),
            [.home, .music, .radio, .spoken]
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.topTabs(
                configuration: .decode("", legacyShowsHome: false),
                visibleSections: [.songs],
                spokenSections: []
            ),
            [.music]
        )
    }

    /// 顶部切换里关掉的格不摆，和资料库显隐、播客订阅无关；打开了但没内容的格也不摆。
    func testMinimalTopTabsHideWhatTheUserTurnedOff() {
        var configuration = MinimalTopTabConfiguration()
        configuration.setShown(false, for: .music)
        configuration.setShown(false, for: .spoken)
        XCTAssertEqual(
            MinimalNavigationPolicy.topTabs(
                configuration: configuration,
                visibleSections: [.songs, .radio, .podcasts],
                spokenSections: [.podcasts]
            ),
            [.home, .radio]
        )
        configuration.setShown(true, for: .spoken)
        XCTAssertEqual(
            MinimalNavigationPolicy.topTabs(
                configuration: configuration,
                visibleSections: [.songs],
                spokenSections: []
            ),
            [.home]
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.availableTopTabs(radioShown: false, hasSpokenSections: true),
            [.home, .music, .spoken]
        )
    }

    /// 资料库槽位落在顶栏上排在最前的音乐、电台或有声；只剩首页时停的页没了就回首页。
    func testMinimalLandingFollowsTheFirstVisibleTab() {
        XCTAssertEqual(MinimalNavigationPolicy.libraryLandingTab(topTabs: [.home, .music, .radio]), .music)
        XCTAssertEqual(MinimalNavigationPolicy.libraryLandingTab(topTabs: [.home, .radio, .spoken]), .radio)
        XCTAssertEqual(MinimalNavigationPolicy.libraryLandingTab(topTabs: [.spoken, .home]), .spoken)
        XCTAssertEqual(MinimalNavigationPolicy.libraryLandingTab(topTabs: [.home]), .music)
        XCTAssertEqual(
            MinimalNavigationPolicy.landingPage(topTabs: [.home, .radio], librarySection: .radio),
            .librarySection(.radio)
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.landingPage(topTabs: [.home], librarySection: .songs),
            .home
        )
    }

    func testMinimalTabsReturnToTheirRememberedSection() {
        let music: [LibrarySection] = [.songs, .albums, .artists]
        XCTAssertEqual(
            MinimalNavigationPolicy.section(
                for: .music, remembered: .albums, musicSections: music, spokenSections: []
            ),
            .albums
        )
        // 记住的分类被藏了：回到排在最前的那一类。
        XCTAssertEqual(
            MinimalNavigationPolicy.section(
                for: .music, remembered: .genres, musicSections: music, spokenSections: []
            ),
            .songs
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.section(
                for: .music, remembered: nil, musicSections: [], spokenSections: []
            ),
            .songs
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.section(
                for: .spoken, remembered: .podcasts, musicSections: music,
                spokenSections: [.spokenWord, .podcasts]
            ),
            .podcasts
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.section(
                for: .radio, remembered: nil, musicSections: music, spokenSections: []
            ),
            .radio
        )
        XCTAssertNil(
            MinimalNavigationPolicy.section(
                for: .home, remembered: .songs, musicSections: music, spokenSections: []
            )
        )
    }

    func testMinimalSelectedPageMapsTabSlots() {
        XCTAssertEqual(
            MinimalNavigationPolicy.selectedPage(
                selectedTab: 0, activeLibrarySection: .songs, fallbackSection: .songs
            ),
            .home
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.selectedPage(
                selectedTab: 1, activeLibrarySection: .radio, fallbackSection: .songs
            ),
            .librarySection(.radio)
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.selectedPage(
                selectedTab: 1, activeLibrarySection: nil, fallbackSection: .albums
            ),
            .librarySection(.albums)
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.selectedPage(
                selectedTab: 2, activeLibrarySection: .songs, fallbackSection: .songs
            ),
            .search
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.selectedPage(
                selectedTab: 3, activeLibrarySection: .songs, fallbackSection: .songs
            ),
            .settings
        )
        XCTAssertEqual(MinimalNavigationPage.librarySection(.podcasts).topTab, .spoken)
        XCTAssertEqual(MinimalNavigationPage.librarySection(.genres).topTab, .music)
        XCTAssertNil(MinimalNavigationPage.search.topTab)
    }

    func testHiddenCategoriesStayHiddenInMinimalModeAndOldOrdersKeepTheirRelativeOrder() {
        let oldOrder: [LibrarySection] = [.radio, .albums, .songs, .artists, .genres, .playlists, .recommendations]
        let order = LibraryDisplayConfiguration.decodeSectionOrder(
            LibraryDisplayConfiguration.encodeSectionOrder(oldOrder)
        )
        XCTAssertEqual(order.filter(oldOrder.contains), oldOrder)
        let hidden: Set<LibrarySection> = [.recommendations, .favorites, .spokenWord, .folders, .statistics]
        let visible = LibraryDisplayConfiguration.visibleSections(
            orderRawValue: LibraryDisplayConfiguration.encodeSectionOrder(order),
            hiddenRawValue: LibraryDisplayConfiguration.encodeHiddenSections(hidden)
        )
        XCTAssertTrue(hidden.isDisjoint(with: visible))
        let music = MinimalNavigationPolicy.musicSections(visibleSections: visible)
        XCTAssertTrue(hidden.isDisjoint(with: music))
        XCTAssertEqual(music, visible.filter { $0 != .radio && $0 != .podcasts && $0 != .spokenWord })
    }

    func testAllCategoriesCanBeHiddenWithoutRestoringRecommendations() {
        let visible = LibraryDisplayConfiguration.visibleSections(
            orderRawValue: "",
            hiddenRawValue: LibraryDisplayConfiguration.encodeHiddenSections(Set(LibrarySection.allCases))
        )
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(MinimalNavigationPolicy.musicSections(visibleSections: visible), [])
        XCTAssertEqual(
            MinimalNavigationPolicy.topTabs(configuration: .decode(""), visibleSections: visible, spokenSections: []),
            [.home, .music]
        )
    }

    func testMinimalDeepLinksSelectTheirLibraryCategory() {
        XCTAssertNil(MinimalNavigationPolicy.section(for: .root))
        XCTAssertEqual(
            MinimalNavigationPolicy.section(for: .section(.songs)),
            .songs
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.section(for: .section(.radio)),
            .radio
        )
        XCTAssertEqual(
            MinimalNavigationPolicy.section(for: .song("song-id")),
            .songs
        )
    }

    func testMinimalChromeHidesOnlyForTheSelectedDetailScope() {
        XCTAssertTrue(
            MinimalNavigationChromePolicy.hidesTopNavigation(
                mode: .minimal,
                selectedTab: 1,
                detailScopes: [.library]
            )
        )
        XCTAssertFalse(
            MinimalNavigationChromePolicy.hidesTopNavigation(
                mode: .minimal,
                selectedTab: 2,
                detailScopes: [.library]
            )
        )
        XCTAssertFalse(
            MinimalNavigationChromePolicy.hidesTopNavigation(
                mode: .standard,
                selectedTab: 1,
                detailScopes: [.library]
            )
        )
        XCTAssertFalse(
            MinimalNavigationChromePolicy.hidesTopNavigation(
                mode: .minimal,
                selectedTab: 1,
                detailScopes: [.library],
                returningScopes: [.library]
            )
        )
    }
}

final class SongSelectionLayoutTests: XCTestCase {
    func testCheckmarkScalesWithinTheReservedLeadingSlot() {
        XCTAssertEqual(
            SongSelectionLayoutMetrics.symbolSize(forScaledValue: 14),
            SongSelectionLayoutMetrics.baseSymbolSize
        )
        XCTAssertEqual(
            SongSelectionLayoutMetrics.symbolSize(forScaledValue: 24),
            24
        )
        XCTAssertEqual(
            SongSelectionLayoutMetrics.symbolSize(forScaledValue: 40),
            SongSelectionLayoutMetrics.maximumSymbolSize
        )
        XCTAssertLessThanOrEqual(
            SongSelectionLayoutMetrics.maximumSymbolSize,
            SongSelectionLayoutMetrics.leadingSlotWidth
        )
        XCTAssertGreaterThanOrEqual(
            SongSelectionLayoutMetrics.minimumRowHeight,
            44
        )
    }
}

#if os(iOS)
@MainActor
final class ListeningStatsLayoutTests: XCTestCase {
    func testWeeklyCalendarFormLayoutSettlesOnCompactPhone() async throws {
        try await assertCalendarLayoutSettles(range: .week)
    }

    func testMonthlyCalendarFormLayoutSettlesOnCompactPhone() async throws {
        try await assertCalendarLayoutSettles(range: .month)
    }

    func testYearlyCalendarFormLayoutSettlesOnCompactPhone() async throws {
        try await assertCalendarLayoutSettles(range: .year)
    }

    func testAllTimeCalendarFormLayoutSettlesOnCompactPhone() async throws {
        try await assertCalendarLayoutSettles(range: .all)
    }

    private func assertCalendarLayoutSettles(range: ServerListeningStatsRange) async throws {
        let calendar = ListeningCalendar.current
        let today = calendar.startOfDay(for: Date())
        let counts = (0..<400).map { offset in
            (date: calendar.date(byAdding: .day, value: -offset, to: today)!, count: offset % 13)
        }
        for typeSize in [DynamicTypeSize.large, .accessibility3] {
            let host = UIHostingController(rootView: NavigationStack {
                Form {
                    Section {
                        MobileListeningActivityView(counts: counts, range: range)
                            .padding(.vertical, 4)
                    }
                }
                .navigationTitle("stats_title")
                .navigationBarTitleDisplayMode(.inline)
            }
            .environment(\.locale, Locale(identifier: "ru_RU"))
            .environment(\.dynamicTypeSize, typeSize))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
            window.overrideUserInterfaceStyle = .light
            window.rootViewController = host
            window.isHidden = false
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            for width in [375.0, 320.0, 430.0, 375.0] {
                window.frame.size.width = width
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                let list = try XCTUnwrap(collectionView(in: host.view))
                XCTAssertFalse(list.visibleCells.isEmpty, "The calendar must actually render in a self-sizing list cell")
                let expectedHeight = list.contentSize.height
                XCTAssertGreaterThan(expectedHeight, 100)
                for _ in 0..<5 {
                    host.view.setNeedsLayout()
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                    XCTAssertEqual(list.contentSize.height, expectedHeight, accuracy: 1,
                                   "Repeated measurement at the same width must not change the row height")
                }
                if width == 320 {
                    let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                        host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "calendar-\(range.rawValue)-\(typeSize)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                list.setContentOffset(CGPoint(x: 0, y: max(0, list.contentSize.height - list.bounds.height)), animated: false)
                list.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                list.setContentOffset(.zero, animated: false)
            }
        }
    }

    private func collectionView(in view: UIView) -> UICollectionView? {
        if let collection = view as? UICollectionView { return collection }
        return view.subviews.lazy.compactMap { self.collectionView(in: $0) }.first
    }
}

@MainActor
final class SongSelectionViewIdentityTests: XCTestCase {
    func testLeadingRowKeepsItsMenuHostWhenSelectionChanges() async throws {
        try await assertRowSurvivesSelection(style: .leading)
    }

    func testOverlayRowKeepsItsMenuHostWhenSelectionChanges() async throws {
        try await assertRowSurvivesSelection(style: .overlay)
    }

    private func assertRowSurvivesSelection(style: SongSelectionStyle) async throws {
        let selection = SongSelectionModel()
        let probe = SongSelectionViewIdentityProbe()
        let host = UIHostingController(rootView:
            SongSelectionIdentityView(probe: probe)
                .frame(height: 60)
                .contextMenu {
                    Button("batch_select") { selection.activate(seed: "song") }
                }
                .songSelectable(songID: "song", selection: selection, style: style, orderedIDs: { ["song"] })
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let originalView = try XCTUnwrap(probe.createdViews.first)
        XCTAssertEqual(probe.createdViews.count, 1)

        for _ in 0..<2 {
            selection.activate(seed: "song")
            try await Task.sleep(for: .milliseconds(100))
            host.view.layoutIfNeeded()
            XCTAssertEqual(probe.createdViews.count, 1, "Entering selection must keep the menu source alive")
            XCTAssertTrue(probe.createdViews.first === originalView)
            XCTAssertNotNil(originalView.window)

            selection.deactivate()
            try await Task.sleep(for: .milliseconds(100))
            host.view.layoutIfNeeded()
            XCTAssertEqual(probe.createdViews.count, 1, "Leaving selection must preserve row identity")
            XCTAssertNotNil(originalView.window)
        }
    }
}

@MainActor
final class SongMenuPresentationTests: XCTestCase {
    func testDownloadProgressOnlyInvalidatesBadgeAndStateChangesInvalidateMenu() {
        let entry = OfflineAudioSnapshotEntry(snapshot: OfflineAudioCacheSnapshot(
            state: .downloading, progress: 0, byteCount: 0, errorMessage: nil
        ))
        let menuUpdates = OSAllocatedUnfairLock(initialState: 0)
        let badgeUpdates = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = entry.state
        } onChange: {
            menuUpdates.withLock { $0 += 1 }
        }

        for progress in 1...5 {
            withObservationTracking {
                _ = entry.snapshot
            } onChange: {
                badgeUpdates.withLock { $0 += 1 }
            }
            entry.update(OfflineAudioCacheSnapshot(
                state: .downloading, progress: Double(progress) / 10,
                byteCount: Int64(progress * 100), errorMessage: nil
            ))
            XCTAssertEqual(menuUpdates.withLock { $0 }, 0)
            XCTAssertEqual(badgeUpdates.withLock { $0 }, progress)
        }

        entry.update(OfflineAudioCacheSnapshot(
            state: .pinned, progress: nil, byteCount: 1000, errorMessage: nil
        ))
        XCTAssertEqual(menuUpdates.withLock { $0 }, 1)
        XCTAssertEqual(entry.state, .pinned)
        XCTAssertTrue(entry.snapshot.isDownloaded)

        withObservationTracking {
            _ = entry.state
        } onChange: {
            menuUpdates.withLock { $0 += 1 }
        }
        entry.update(OfflineAudioCacheSnapshot(
            state: .pinned, progress: nil, byteCount: 1200, errorMessage: nil
        ))
        XCTAssertEqual(menuUpdates.withLock { $0 }, 1, "Cache bookkeeping must not rebuild an open menu")
    }

    func testPinFeedbackFitsContentAndSupportsLargeText() async throws {
        let host = UIHostingController(rootView: PMToastCapsule(message: "已置顶", systemImage: "checkmark", tint: .red))
        let size = host.sizeThatFits(in: CGSize(width: 350, height: 200))
        XCTAssertLessThan(size.width, 180, "A short confirmation should not stretch across the screen")
        XCTAssertGreaterThan(size.height, 30)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.backgroundColor = .systemBackground
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "compact-pin-feedback"
        attachment.lifetime = .keepAlways
        add(attachment)

        let large = UIHostingController(rootView: PMToastCapsule(message: "Moved 123 songs to the top", systemImage: "checkmark", tint: .red).environment(\.dynamicTypeSize, .accessibility3))
        let largeSize = large.sizeThatFits(in: CGSize(width: 280, height: 500))
        XCTAssertLessThanOrEqual(largeSize.width, 280)
        XCTAssertGreaterThan(largeSize.height, size.height)
    }
}

@MainActor
private final class SongSelectionViewIdentityProbe {
    var createdViews: [UIView] = []
}

private struct SongSelectionIdentityView: UIViewRepresentable {
    let probe: SongSelectionViewIdentityProbe

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        probe.createdViews.append(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif

final class PlayerAppearancePreferencesTests: XCTestCase {
    func testEveryImmersiveEffectDisplaysLyricsButNativeDoesNot() {
        XCTAssertFalse(FullscreenPlayerEffect.native.displaysLyrics)
        XCTAssertTrue(FullscreenPlayerEffect.immersiveCases.allSatisfy(\.displaysLyrics))
    }

    #if os(iOS)
    func testPlayerEffectDrawerCanReturnToNativeFullscreen() {
        XCTAssertEqual(ImmersiveEffectDrawer.fullscreenCases.first, .native)
        XCTAssertEqual(Set(ImmersiveEffectDrawer.fullscreenCases.map(\.id)),
                       Set(FullscreenPlayerEffect.allCases.map(\.id)))
    }
    #endif

    func testRetiredFullscreenEffectsMigrateToTheClosestSurvivingOne() {
        let expectations: [String: FullscreenPlayerEffect] = [
            "coverFlow": .coverGallery,
            "cover": .coverGallery,
            "coverDriven": .coverGallery,
            "mirrorStage": .spectrumHorizon,
            "kineticTitle": .flowingLines,
            "lyrics": .flowingLines,
            "starryNight": .auroraVeil,
            "starField": .auroraVeil,
        ]
        for (stored, expected) in expectations {
            XCTAssertEqual(FullscreenPlayerEffect(rawValue: stored), expected, stored)
            XCTAssertEqual(
                ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                    selectedRawValue: stored,
                    hasSynchronizedLyrics: true,
                    hasArtwork: true
                ),
                expected.rawValue,
                stored
            )
        }
        for effect in FullscreenPlayerEffect.allCases {
            XCTAssertEqual(FullscreenPlayerEffect(rawValue: effect.rawValue), effect)
        }
        // 未升级的设备经 iCloud 读到的仍是这个存储值。
        XCTAssertEqual(FullscreenPlayerEffect.auroraVeil.rawValue, "auroraVeil")
    }

    /// 封面流(#191)：追加在末尾(Mac 数字快捷键不错位)，存储值不占旧别名 "coverFlow"，
    /// 归在随封面变化的那一组，并有自己的舞台。
    func testCoverFlowIsAppendedWithItsOwnStoredValue() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .albumFlow), 8)
        XCTAssertEqual(FullscreenPlayerEffect.albumFlow.rawValue, "albumFlow")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "albumFlow"), .albumFlow)
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "coverFlow"), .coverGallery)
        XCTAssertEqual(FullscreenPlayerEffect.albumFlow.collection, .coverReactive)
        XCTAssertEqual(FullscreenPlayerEffect.albumFlow.scene, .albumFlow)
        XCTAssertFalse(FullscreenPlayerEffect.albumFlow.usesRealtimeSpectrum)
    }

    /// 克拉尼沙画追加在封面流之后，归在声音响应那一组，要开实时频谱。
    func testChladniPlateIsAppendedAfterCoverFlow() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .chladniPlate), 9)
        XCTAssertEqual(FullscreenPlayerEffect.chladniPlate.rawValue, "chladniPlate")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "chladniPlate"), .chladniPlate)
        XCTAssertEqual(FullscreenPlayerEffect.chladniPlate.collection, .audioReactive)
        XCTAssertEqual(FullscreenPlayerEffect.chladniPlate.scene, .chladniPlate)
        XCTAssertTrue(FullscreenPlayerEffect.chladniPlate.usesRealtimeSpectrum)
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "chladniPlate",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "chladniPlate"
        )
    }

    /// 萤火同步追加在克拉尼沙画之后，归在声音响应那一组，要开实时频谱。
    func testFireflySyncIsAppendedAfterChladniPlate() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .fireflySync), 10)
        XCTAssertEqual(FullscreenPlayerEffect.fireflySync.rawValue, "fireflySync")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "fireflySync"), .fireflySync)
        XCTAssertEqual(FullscreenPlayerEffect.fireflySync.collection, .audioReactive)
        XCTAssertEqual(FullscreenPlayerEffect.fireflySync.scene, .fireflySync)
        XCTAssertTrue(FullscreenPlayerEffect.fireflySync.usesRealtimeSpectrum)
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "fireflySync",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "fireflySync"
        )
    }

    /// 神经共鸣追加在萤火同步之后，归在声音响应那一组，要开实时频谱。
    func testFlyBrainIsAppendedAfterFireflySync() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .flyBrain), 11)
        XCTAssertEqual(FullscreenPlayerEffect.flyBrain.rawValue, "flyBrain")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "flyBrain"), .flyBrain)
        XCTAssertEqual(FullscreenPlayerEffect.flyBrain.collection, .audioReactive)
        XCTAssertEqual(FullscreenPlayerEffect.flyBrain.scene, .flyBrain)
        XCTAssertTrue(FullscreenPlayerEffect.flyBrain.usesRealtimeSpectrum)
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "flyBrain",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "flyBrain"
        )
    }

    /// 动态歌词追加在最后，归在场景动态那一组，不读频谱。
    func testKineticLyricsKeepsItsStoredValueAndIndex() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .kineticLyrics), 12)
        XCTAssertEqual(FullscreenPlayerEffect.kineticLyrics.rawValue, "kineticLyrics")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "kineticLyrics"), .kineticLyrics)
        XCTAssertEqual(FullscreenPlayerEffect.kineticLyrics.collection, .sceneMotion)
        XCTAssertEqual(FullscreenPlayerEffect.kineticLyrics.scene, .kineticLyrics)
        XCTAssertFalse(FullscreenPlayerEffect.kineticLyrics.usesRealtimeSpectrum)
        // 旧版本留下的「歌词舞台」别名仍然迁到流动声纹，不会被新效果接走。
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "lyricStage"), .flowingLines)
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "kineticLyrics",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "kineticLyrics"
        )
    }

    /// 水彩绘本排在第 13 位，归在场景动态那一组；有频谱就读、读不到不提示，只有它用浅色画面。
    func testWatercolorStorybookKeepsItsStoredValueAndIndex() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .watercolorStorybook), 13)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorStorybook.rawValue, "watercolorStorybook")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "watercolorStorybook"), .watercolorStorybook)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorStorybook.collection, .sceneMotion)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorStorybook.scene, .watercolorStorybook)
        XCTAssertFalse(FullscreenPlayerEffect.watercolorStorybook.usesRealtimeSpectrum)
        XCTAssertTrue(FullscreenPlayerEffect.watercolorStorybook.readsRealtimeSpectrum)
        XCTAssertEqual(FullscreenPlayerEffect.allCases.filter(\.prefersLightContent), [.watercolorStorybook])
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "watercolorStorybook",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "watercolorStorybook"
        )
    }

    /// 水彩小剧场追加在最后，归在场景动态那一组；有频谱就读、读不到不提示，控件照深色画面配。
    func testWatercolorTheaterIsAppendedLast() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.last, .watercolorTheater)
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .watercolorTheater), 14)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorTheater.rawValue, "watercolorTheater")
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "watercolorTheater"), .watercolorTheater)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorTheater.collection, .sceneMotion)
        XCTAssertEqual(FullscreenPlayerEffect.watercolorTheater.scene, .watercolorTheater)
        XCTAssertFalse(FullscreenPlayerEffect.watercolorTheater.usesRealtimeSpectrum)
        XCTAssertTrue(FullscreenPlayerEffect.watercolorTheater.readsRealtimeSpectrum)
        XCTAssertFalse(FullscreenPlayerEffect.watercolorTheater.prefersLightContent)
        XCTAssertEqual(
            ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: "watercolorTheater",
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ),
            "watercolorTheater"
        )
    }

    @MainActor
    func testDiscPositionDragPersistsAndResetRestoresCenter() throws {
        let suite = "DiscPositionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let position = ImmersiveDiscPosition(defaults: defaults)
        let layout = ImmersiveDiscLayout(content: CGRect(x: 20, y: 80, width: 900, height: 600),
                                         portrait: false, hasTonearm: true, spacing: 40)
        let frame = layout.frame(at: position.value)
        XCTAssertFalse(position.drag(start: .zero, translation: CGSize(width: 20, height: 30), layout: layout))
        let center = CGPoint(x: frame.minX + layout.diameter / 2, y: frame.midY)
        XCTAssertTrue(position.drag(start: center, translation: CGSize(width: layout.travel.width / 4, height: 0), layout: layout))
        XCTAssertEqual(position.value.x, 0.75, accuracy: 0.001)
        XCTAssertEqual(ImmersiveDiscPosition(defaults: defaults).value.x, 0.5)
        position.endDrag()
        XCTAssertFalse(position.isDragging)
        XCTAssertEqual(ImmersiveDiscPosition(defaults: defaults).value.x, 0.75, accuracy: 0.001)
        position.reset()
        XCTAssertEqual(ImmersiveDiscPosition(defaults: defaults).value, CGPoint(x: 0.5, y: 0.5))
    }

    func testDiscStylesShareOneEffectWithoutChangingExistingShortcuts() {
        XCTAssertEqual(FullscreenPlayerEffect.allCases.last, .watercolorTheater)
        XCTAssertEqual(FullscreenPlayerEffect.allCases.firstIndex(of: .vinylDeck), 4)
        XCTAssertEqual(FullscreenPlayerEffect(rawValue: "compactDisc"), .vinylDeck)
        XCTAssertEqual(FullscreenPlayerEffect.allCases.filter { $0.scene == .vinylDeck }, [.vinylDeck])
        XCTAssertTrue(ImmersiveDiscStyle.vinyl.hasTonearm)
        XCTAssertFalse(ImmersiveDiscStyle.compactDisc.hasTonearm)
    }

    func testCoverFlowNeighboursMapOffsetsOntoBothSides() {
        func item(_ id: String) -> AlbumFlowNeighbors.Item {
            AlbumFlowNeighbors.Item(
                id: "entry-\(id)",
                song: Song(id: id, title: id, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "flow")
            )
        }
        let neighbors = AlbumFlowNeighbors(before: [item("b1"), item("b2")], after: [item("a1")])
        XCTAssertEqual(neighbors.song(at: -1)?.id, "b1")
        XCTAssertEqual(neighbors.song(at: -2)?.id, "b2")
        XCTAssertNil(neighbors.song(at: -3))
        XCTAssertEqual(neighbors.song(at: 1)?.id, "a1")
        XCTAssertNil(neighbors.song(at: 2))
        XCTAssertNil(neighbors.song(at: 0), "The playing entry is not a neighbour")
        // 每张按队列条目区分；中间这张的身份由刷新时带进来。
        XCTAssertEqual(neighbors.itemID(at: -1), "entry-b1")
        XCTAssertNil(neighbors.itemID(at: 0))
        XCTAssertNil(neighbors.itemID(at: 3))
        let centered = AlbumFlowNeighbors(centerID: "entry-now", before: [], after: [item("a2")])
        XCTAssertEqual(centered.itemID(at: 0), "entry-now")
        XCTAssertEqual(centered.itemID(at: 1), "entry-a2")
        // 浏览中的那张在队列变了以后按身份找回位置。
        XCTAssertEqual(neighbors.offset(ofItemID: "entry-b2"), -2)
        XCTAssertEqual(neighbors.offset(ofItemID: "entry-a1"), 1)
        XCTAssertEqual(centered.offset(ofItemID: "entry-now"), 0)
        XCTAssertNil(centered.offset(ofItemID: "entry-b1"))
        XCTAssertFalse(PlayerAppearancePreferences.entersFullscreenInLandscapeByDefault)
    }

    func testLyricsInteractionPreferencesUseSafeDefaultsAndHonorOverrides() {
        let suiteName = "PlayerAppearancePreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(PlayerAppearancePreferences.keepsScreenAwakeInPlayerByDefault)
        XCTAssertTrue(PlayerAppearancePreferences.tapLyricsToSeekIsEnabled(defaults: defaults))

        defaults.set(false, forKey: PlayerAppearancePreferences.tapLyricsToSeekKey)
        XCTAssertFalse(PlayerAppearancePreferences.tapLyricsToSeekIsEnabled(defaults: defaults))
    }
}

final class AutomaticOfflineSafetyTests: XCTestCase {
    func testPathFamilyProtectsEveryTransferAndRefreshArtifact() {
        XCTAssertEqual(
            AudioCachePathFamily.relativePaths(for: "source/song.flac"),
            [
                "source/song.flac",
                "source/song.flac.installing",
                "source/song.flac.partial",
                "source/song.flac.partial\(CloudPlaybackSource.prewarmMarkerSuffix)",
                "source/song.flac.offline",
                "source/song.flac.refresh",
                "source/song.flac.refresh.installing",
                "source/song.flac.refresh.offline",
                "source/song.flac.compact.m4a",
            ]
        )
    }

    func testSourceWideFailuresDoNotTurnEveryCooldownIntoAnAuthPrompt() {
        let unauthorized = AutomaticOfflineFailureClassifier.classify(
            CloudDriveError.apiError(401, "unauthorized")
        )
        let forbidden = AutomaticOfflineFailureClassifier.classify(
            CloudDriveError.apiError(403, "forbidden")
        )
        let rateLimited = AutomaticOfflineFailureClassifier.classify(
            CloudDriveError.apiError(429, "slow down")
        )
        let serverError = AutomaticOfflineFailureClassifier.classify(
            CloudDriveError.apiError(503, "unavailable")
        )

        XCTAssertEqual(unauthorized, .authentication)
        XCTAssertTrue(unauthorized.authenticationRequired)
        XCTAssertTrue(unauthorized.requiresSourceCooldown)
        XCTAssertEqual(forbidden, .sourceAccessDenied)
        XCTAssertFalse(forbidden.authenticationRequired)
        XCTAssertTrue(forbidden.requiresSourceCooldown)
        XCTAssertEqual(rateLimited, .rateLimited)
        XCTAssertFalse(rateLimited.authenticationRequired)
        XCTAssertTrue(rateLimited.requiresSourceCooldown)
        XCTAssertEqual(serverError, .sourceUnavailable)
        XCTAssertFalse(serverError.authenticationRequired)
        XCTAssertTrue(serverError.requiresSourceCooldown)
    }

    func testSourceUnavailableCooldownDefersOnlySiblingJobs() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cooldown = now.addingTimeInterval(120)
        XCTAssertEqual(
            AutomaticOfflineSourceCooldownPolicy.adjustedAttemptDate(
                current: now,
                jobSourceID: "source-a",
                failedSourceID: "source-a",
                cooldownUntil: cooldown,
                failureKind: .sourceUnavailable
            ),
            cooldown
        )
        XCTAssertEqual(
            AutomaticOfflineSourceCooldownPolicy.adjustedAttemptDate(
                current: now,
                jobSourceID: "source-b",
                failedSourceID: "source-a",
                cooldownUntil: cooldown,
                failureKind: .sourceUnavailable
            ),
            now
        )
        XCTAssertEqual(
            AutomaticOfflineSourceCooldownPolicy.adjustedAttemptDate(
                current: now,
                jobSourceID: "source-a",
                failedSourceID: "source-a",
                cooldownUntil: cooldown,
                failureKind: .transient
            ),
            now
        )
    }

    func testDiscardCanCreditUntrustedBytesButPreserveRequiresDoubleSpace() {
        let physical = Int64(300 * 1_024 * 1_024)
        let recoverable = Int64(400 * 1_024 * 1_024)
        let discardAvailable = AutomaticOfflineDiskAdmissionPolicy.adjustedAvailableBytes(
            physicalAvailableBytes: physical,
            refreshDisposition: .discardUntrusted,
            recoverableArtifactBytes: recoverable
        )
        let preserveAvailable = AutomaticOfflineDiskAdmissionPolicy.adjustedAvailableBytes(
            physicalAvailableBytes: physical,
            refreshDisposition: .preserveExisting,
            recoverableArtifactBytes: recoverable
        )

        XCTAssertEqual(discardAvailable, physical + recoverable)
        XCTAssertEqual(preserveAvailable, physical)
        XCTAssertEqual(
            AutomaticOfflineDownloadPolicy.eligibility(
                applicationIsActive: true,
                hasDeterminedNetwork: true,
                isReachable: true,
                isExpensive: false,
                isConstrained: false,
                isLowPowerModeEnabled: false,
                hasSeriousThermalPressure: false,
                availableDiskBytes: discardAvailable,
                expectedDownloadBytes: 100 * 1_024 * 1_024,
                isPlaybackBuffering: false
            ),
            .allowed
        )
    }

    func testDiscardDeletionLeaseWaitsForAnActiveArtifactUser() async {
        let path = "lease-test/\(UUID().uuidString).flac"
        let acquiredActive = await AudioCacheManager.shared.acquirePathFamilyLease(path: path)
        let active = try! XCTUnwrap(acquiredActive)
        let acquiredReplacement = await AudioCacheManager.shared.acquirePathFamilyLease(path: path)
        let replacement = try! XCTUnwrap(acquiredReplacement)
        let hasActiveLease = await AudioCacheManager.shared.pathFamilyHasOtherLeases(
            path: path,
            excluding: replacement
        )
        XCTAssertTrue(hasActiveLease)
        await AudioCacheManager.shared.releasePathFamilyLease(active)
        let hasLeaseAfterRelease = await AudioCacheManager.shared.pathFamilyHasOtherLeases(
            path: path,
            excluding: replacement
        )
        XCTAssertFalse(hasLeaseAfterRelease)
        await AudioCacheManager.shared.releasePathFamilyLease(replacement)
    }

    func testDiscardRetryDeletesOnlyCanonicalBytesAndKeepsRefreshResumeData() {
        let canonical = URL(fileURLWithPath: "/cache/song.flac")
        let cleanupPaths = Set(
            AutomaticOfflineUntrustedCleanupPolicy.canonicalURLs(for: canonical).map(\.path)
        )

        XCTAssertTrue(cleanupPaths.contains(canonical.path))
        XCTAssertTrue(cleanupPaths.contains(canonical.path + ".offline"))
        XCTAssertTrue(cleanupPaths.contains(canonical.path + ".compact.m4a"))
        XCTAssertFalse(cleanupPaths.contains(canonical.path + ".refresh"))
        XCTAssertFalse(cleanupPaths.contains(canonical.path + ".refresh.installing"))
        XCTAssertFalse(cleanupPaths.contains(canonical.path + ".refresh.offline"))
    }

    func testRecoverableDiskCreditUsesSparseAllocatedBytes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticOfflineSparseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = directory.appendingPathComponent("song.flac")
        XCTAssertTrue(FileManager.default.createFile(atPath: canonical.path, contents: Data([0x01])))
        let handle = try FileHandle(forWritingTo: canonical)
        try handle.truncate(atOffset: 1_024 * 1_024 * 1_024)
        try handle.close()

        let values = try canonical.resourceValues(forKeys: [
            .fileSizeKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
        ])
        let logicalBytes = Int64(values.fileSize ?? 0)
        let allocatedBytes = Int64(
            values.totalFileAllocatedSize
                ?? values.fileAllocatedSize
                ?? 0
        )
        let credited = AutomaticOfflineUntrustedCleanupPolicy.recoverableAllocatedBytes(
            for: canonical
        )

        XCTAssertEqual(logicalBytes, 1_024 * 1_024 * 1_024)
        XCTAssertEqual(credited, allocatedBytes)
        XCTAssertLessThan(credited, logicalBytes)
    }

    func testAlwaysDownloadAllowsBoundedStreamDescriptorResolution() {
        let streamDescriptor = Song(
            id: "stream",
            title: "Unbounded stream",
            fileFormat: .mp3,
            filePath: "radio.strm",
            sourceID: "source",
            fileSize: 0
        )
        let ordinarySong = Song(
            id: "file",
            title: "Bounded file",
            fileFormat: .mp3,
            filePath: "song.mp3",
            sourceID: "source",
            fileSize: 1_024
        )
        var unknownSizeSong = ordinarySong
        unknownSizeSong.id = "unknown"
        unknownSizeSong.fileSize = 0

        XCTAssertTrue(AutomaticOfflineSongPolicy.supports(streamDescriptor))
        XCTAssertFalse(AutomaticOfflineSongPolicy.supports(unknownSizeSong))
        XCTAssertTrue(AutomaticOfflineSongPolicy.supports(ordinarySong))
    }

    func testAutomaticRefreshNeverCoalescesWithAWeakerOrManualTransfer() {
        XCTAssertFalse(AutomaticOfflineTaskJoinPolicy.canJoin(
            existingArtifactSignature: nil,
            existingDisposition: .none,
            requestedArtifactSignature: "desired-artifact",
            requestedDisposition: .preserveExisting
        ))
        XCTAssertFalse(AutomaticOfflineTaskJoinPolicy.canJoin(
            existingArtifactSignature: "desired-artifact",
            existingDisposition: .preserveExisting,
            requestedArtifactSignature: nil,
            requestedDisposition: .none
        ))
        XCTAssertFalse(AutomaticOfflineTaskJoinPolicy.canJoin(
            existingArtifactSignature: "desired-artifact",
            existingDisposition: .none,
            requestedArtifactSignature: nil,
            requestedDisposition: .none
        ))
        XCTAssertTrue(AutomaticOfflineTaskJoinPolicy.canJoin(
            existingArtifactSignature: nil,
            existingDisposition: .none,
            requestedArtifactSignature: nil,
            requestedDisposition: .none
        ))
        XCTAssertTrue(AutomaticOfflineTaskJoinPolicy.canJoin(
            existingArtifactSignature: "desired-artifact",
            existingDisposition: .discardUntrusted,
            requestedArtifactSignature: "desired-artifact",
            requestedDisposition: .preserveExisting
        ))
    }

    func testBlockedUntrustedArtifactCannotBeUsedByBackgroundReaders() {
        let path = "source/song.flac"
        XCTAssertFalse(AutomaticOfflineCachedReadPolicy.allows(
            path: path,
            blockedPaths: [path]
        ))
        XCTAssertTrue(AutomaticOfflineCachedReadPolicy.allows(
            path: path,
            blockedPaths: []
        ))
    }

    func testArtifactProvenanceFailsClosedAndChangesWithScopeOrRevision() {
        let baseline = AutomaticOfflineArtifactPolicy.signature(
            sourceID: "source",
            filePath: "/album/disc.flac",
            fileFormat: "flac",
            fileSize: 42_000,
            revision: "rev-1",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            sourceIdentitySignature: "endpoint-a"
        )
        let movedAccount = AutomaticOfflineArtifactPolicy.signature(
            sourceID: "source",
            filePath: "/album/disc.flac",
            fileFormat: "flac",
            fileSize: 42_000,
            revision: "rev-1",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            sourceIdentitySignature: "endpoint-b"
        )
        let replacedContent = AutomaticOfflineArtifactPolicy.signature(
            sourceID: "source",
            filePath: "/album/disc.flac",
            fileFormat: "flac",
            fileSize: 42_000,
            revision: "rev-2",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            sourceIdentitySignature: "endpoint-a"
        )

        XCTAssertTrue(AutomaticOfflineArtifactPolicy.provenanceIsTrusted(
            recordedArtifactSignature: baseline,
            desiredArtifactSignature: baseline
        ))
        XCTAssertFalse(AutomaticOfflineArtifactPolicy.provenanceIsTrusted(
            recordedArtifactSignature: nil,
            desiredArtifactSignature: baseline
        ))
        XCTAssertNotEqual(baseline, movedAccount)
        XCTAssertNotEqual(baseline, replacedContent)
    }

    func testRefreshDispositionNeverDowngradesAnUntrustedReplacement() {
        XCTAssertEqual(
            AutomaticOfflineRefreshDisposition.strongest(.none, .preserveExisting),
            .preserveExisting
        )
        XCTAssertEqual(
            AutomaticOfflineRefreshDisposition.strongest(.preserveExisting, .discardUntrusted),
            .discardUntrusted
        )
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: "old-revision",
                desiredArtifactSignature: "new-revision",
                recordedSourceIdentitySignature: "same-account",
                desiredSourceIdentitySignature: "same-account"
            ),
            .preserveExisting
        )
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: "old-revision",
                desiredArtifactSignature: "new-revision",
                recordedSourceIdentitySignature: "old-account",
                desiredSourceIdentitySignature: "new-account"
            ),
            .discardUntrusted
        )
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: "old-revision",
                desiredArtifactSignature: "new-revision",
                recordedSourceIdentitySignature: nil,
                desiredSourceIdentitySignature: "new-account"
            ),
            .discardUntrusted
        )
    }

    func testAtomicRefreshKeepsOldBytesWhenStagingIsMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticOfflineSafetyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = directory.appendingPathComponent("song.flac")
        let missingStaging = directory.appendingPathComponent("song.flac.refresh")
        try Data("old-playable-bytes".utf8).write(to: canonical)

        XCTAssertThrowsError(
            try OfflineCacheAtomicReplacement.replace(
                staging: missingStaging,
                canonical: canonical
            )
        )
        XCTAssertEqual(try Data(contentsOf: canonical), Data("old-playable-bytes".utf8))
    }

    func testAtomicInstallReplacesTruncatedTargetAndInterruptedStaging() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticOfflineInstallTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.flac")
        let target = directory.appendingPathComponent("song.flac.refresh")
        let interrupted = URL(fileURLWithPath: target.path + ".installing")
        let expected = Data(repeating: 0x5A, count: 64 * 1024)
        try expected.write(to: source)
        try Data(repeating: 0x01, count: 128).write(to: target)
        try Data(repeating: 0x02, count: 64).write(to: interrupted)

        try OfflineCacheAtomicReplacement.install(
            source: source,
            target: target,
            move: false
        )

        XCTAssertEqual(try Data(contentsOf: target), expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
    }

    func testTenThousandJournalPayloadsStayCompactWithoutLyricsDuplication() throws {
        let lyrics = String(repeating: "long lyrics line ", count: 8_192)
        let song = Song(
            id: "song",
            title: "Title",
            fileFormat: .flac,
            filePath: "/album/song.flac",
            sourceID: "source",
            fileSize: 42_000,
            lyricsText: lyrics
        )
        let snapshots = (0..<10_000).map { index -> AutomaticOfflineJobSongSnapshot in
            var indexedSong = song
            indexedSong.id = "song-\(index)"
            return AutomaticOfflineJobSongSnapshot(indexedSong)
        }
        let completionDeltas = (0..<10_000).map { index in
            AutomaticOfflineCompletionDeltaPayload(
                completedSignatures: ["song-\(index)": "content-\(index)"],
                artifactPath: "source/song-\(index).flac",
                artifactSignature: "artifact-\(index)",
                sourceIdentitySignature: "scope",
                sourceID: "source"
            )
        }
        let encoder = JSONEncoder()
        let snapshotData = try encoder.encode(snapshots)
        let deltaData = try encoder.encode(completionDeltas)

        XCTAssertLessThan(snapshotData.count, 2_000_000)
        XCTAssertLessThan(deltaData.count, 3_000_000)
        XCTAssertFalse(String(decoding: snapshotData, as: UTF8.self).contains("long lyrics line"))
    }

    func testTenThousandArtifactQueueBuildsOneLinearCompletionIndex() {
        let desired = (0..<10_000).map { index in
            let artifactIndex = index / 2
            let song = Song(
                id: "song-\(index)",
                title: "Song \(index)",
                fileFormat: .flac,
                filePath: "/album/artifact-\(artifactIndex).flac",
                sourceID: "source",
                fileSize: 42_000
            )
            return AlwaysDownloadDesiredSong(
                song: song,
                playlistIDs: ["playlist"],
                contentSignature: "content-\(index)",
                sourceIdentitySignature: "scope",
                artifactPath: "source/artifact-\(artifactIndex).flac",
                artifactSignature: "artifact-signature-\(artifactIndex)"
            )
        }

        let index = AutomaticOfflineArtifactIndex.make(from: desired)
        XCTAssertEqual(index.count, 5_000)
        XCTAssertEqual(
            Set(index[AutomaticOfflineArtifactIndex.key(
                path: "source/artifact-123.flac",
                signature: "artifact-signature-123"
            )] ?? []),
            ["song-246", "song-247"]
        )
    }

    func testFirstEnableKeepsExistingUntrackedFileAndQueuesOnlyMissingSongs() {
        XCTAssertTrue(AutomaticOfflineArtifactPolicy.isUntracked(
            recordedArtifactSignature: nil,
            recordedSourceIdentitySignature: nil
        ))
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: nil,
                desiredArtifactSignature: "desired-artifact",
                recordedSourceIdentitySignature: nil,
                desiredSourceIdentitySignature: "current-account"
            ),
            .none
        )
        XCTAssertTrue(AutomaticOfflineDownloadPolicy.canAdoptExistingFile(
            desiredSignature: "cached-content",
            completedSignature: nil,
            lastKnownSignature: nil,
            provenanceIsTrusted: true
        ))

        let requiredSongIDs = AutomaticOfflineDownloadPolicy.requiredSongIDs(
            desiredSignatures: [
                "cached": "cached-content",
                "missing": "missing-content",
            ],
            completedSignatures: ["cached": "cached-content"],
            missingSongIDs: ["missing"]
        )
        XCTAssertEqual(requiredSongIDs, ["missing"])
    }

    func testIdentityMismatchInAVerifiedSourceScopeKeepsOldBytesPlayable() {
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: "route-aware-artifact",
                desiredArtifactSignature: "account-scoped-artifact",
                recordedSourceIdentitySignature: "route-aware-scope",
                desiredSourceIdentitySignature: "account-scope",
                sourceScopeIsVerified: true
            ),
            .preserveExisting
        )
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: "route-aware-artifact",
                desiredArtifactSignature: "account-scoped-artifact",
                recordedSourceIdentitySignature: "route-aware-scope",
                desiredSourceIdentitySignature: "account-scope",
                sourceScopeIsVerified: false
            ),
            .discardUntrusted
        )
    }

    func testAddingAPublicAddressKeepsAlwaysDownloadSignatures() throws {
        let source = MusicSource(
            id: "always-download-route-source",
            name: "NAS",
            type: .synology,
            host: "192.168.0.50",
            port: 5_001,
            useSsl: true,
            username: "listener",
            basePath: "/music"
        )
        var withPublicAddress = source
        withPublicAddress.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(
                host: "192.168.0.50",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            ),
            publicEndpoint: SourceConnectionEndpoint(
                host: "nas.example.cn",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            )
        )
        var otherAccount = source
        otherAccount.username = "another-listener"
        let song = Song(
            id: "always-download-route-song",
            title: "Song",
            fileFormat: .flac,
            filePath: "/music/album/song.flac",
            sourceID: source.id,
            fileSize: 42_000
        )
        func desired(_ source: MusicSource) throws -> AlwaysDownloadDesiredSong {
            try XCTUnwrap(AlwaysDownloadCoordinator.makeDesiredSongs(
                selectedPlaylists: [("playlist", [song])],
                sources: [source]
            ).first)
        }

        let before = try desired(source)
        let after = try desired(withPublicAddress)
        XCTAssertEqual(after.sourceIdentitySignature, before.sourceIdentitySignature)
        XCTAssertEqual(after.contentSignature, before.contentSignature)
        XCTAssertEqual(after.artifactSignature, before.artifactSignature)
        XCTAssertNotEqual(after.sourceEndpointSignature, before.sourceEndpointSignature)

        let moved = try desired(otherAccount)
        XCTAssertNotEqual(moved.sourceIdentitySignature, before.sourceIdentitySignature)
        XCTAssertNotEqual(moved.contentSignature, before.contentSignature)
        XCTAssertNotEqual(moved.artifactSignature, before.artifactSignature)

        // 旧版记录用的是含线路的指纹；换算依据必须与旧算法逐字相同。
        let routeAwareScope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        XCTAssertEqual(before.sourceEndpointSignature, routeAwareScope)
        XCTAssertEqual(
            before.legacyArtifactSignature,
            AutomaticOfflineArtifactPolicy.signature(
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat.rawValue,
                fileSize: song.fileSize,
                revision: song.revision,
                lastModified: song.lastModified,
                sourceIdentitySignature: routeAwareScope
            )
        )
        let legacyContentComponents = [
            song.id,
            song.sourceID,
            song.filePath,
            song.fileFormat.rawValue,
            String(song.fileSize),
            song.revision ?? "",
            song.lastModified.map { String($0.timeIntervalSince1970) } ?? "",
            routeAwareScope,
        ]
        XCTAssertEqual(
            before.legacyContentSignature,
            SHA256.hash(data: Data(legacyContentComponents.joined(separator: "\0").utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        )
        XCTAssertNotEqual(before.legacyContentSignature, before.contentSignature)
    }

    func testLegacySignatureTranslationOnlyRewritesExactOldValues() {
        XCTAssertEqual(
            AutomaticOfflineLegacySignaturePolicy.translated(
                "legacy",
                legacy: "legacy",
                current: "current"
            ),
            "current"
        )
        XCTAssertEqual(
            AutomaticOfflineLegacySignaturePolicy.translated(
                "older-route",
                legacy: "legacy",
                current: "current"
            ),
            "older-route"
        )
        XCTAssertNil(AutomaticOfflineLegacySignaturePolicy.translated(
            nil,
            legacy: "legacy",
            current: "current"
        ))
    }

    func testUntrackedFileWhoseKnownContentChangedRefreshesWithoutDeletingFirst() {
        XCTAssertEqual(
            AutomaticOfflineArtifactPolicy.refreshDisposition(
                fileExists: true,
                recordedArtifactSignature: nil,
                desiredArtifactSignature: "desired-artifact",
                recordedSourceIdentitySignature: nil,
                desiredSourceIdentitySignature: "current-account",
                knownContentIsCurrent: false
            ),
            .preserveExisting
        )
        XCTAssertFalse(AutomaticOfflineDownloadPolicy.canAdoptExistingFile(
            desiredSignature: "new-content",
            completedSignature: nil,
            lastKnownSignature: "old-content",
            provenanceIsTrusted: true
        ))
    }

    @MainActor
    func testLargerSamePathReplacementKeepsPinnedCacheUsableDuringReconciliation() async throws {
        let sourceID = "offline-content-growth-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID, name: "QA", type: .webdav,
            host: "offline-cache.invalid", authType: .none
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })
        var original = Song(
            id: "song", title: "Track", fileFormat: .flac,
            filePath: "/album/track.flac", sourceID: sourceID, fileSize: 100
        )
        original.revision = "first"
        var replacement = original
        replacement.fileSize = 200
        replacement.revision = "second"

        let originalDesired = try XCTUnwrap(AlwaysDownloadCoordinator.makeDesiredSongs(
            selectedPlaylists: [("playlist", [original])], sources: [source]
        ).first)
        let replacementDesired = try XCTUnwrap(AlwaysDownloadCoordinator.makeDesiredSongs(
            selectedPlaylists: [("playlist", [replacement])], sources: [source]
        ).first)
        XCTAssertEqual(originalDesired.artifactPath, replacementDesired.artifactPath)
        XCTAssertNotEqual(originalDesired.artifactSignature, replacementDesired.artifactSignature)

        let verifiedSourceIDs = await manager.automaticOfflineVerifiedSourceIDs([sourceID])
        XCTAssertTrue(verifiedSourceIDs.contains(sourceID))
        let relativePath = originalDesired.artifactPath
        let cacheURL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let oldBytes = Data(repeating: 0x5A, count: 100)
        try oldBytes.write(to: cacheURL)

        let initialMissing = await manager.reconcileAutomaticPlaylistPins(
            [originalDesired], generation: 1
        )
        XCTAssertEqual(initialMissing, Set<String>())
        XCTAssertNotNil(manager.cachedURL(for: original))

        let disposition = AutomaticOfflineArtifactPolicy.refreshDisposition(
            fileExists: true,
            recordedArtifactSignature: originalDesired.artifactSignature,
            desiredArtifactSignature: replacementDesired.artifactSignature,
            recordedSourceIdentitySignature: originalDesired.sourceIdentitySignature,
            desiredSourceIdentitySignature: replacementDesired.sourceIdentitySignature,
            sourceScopeIsVerified: true
        )
        XCTAssertEqual(disposition, .preserveExisting)
        _ = await manager.reconcileAutomaticOfflineProvenance(
            [relativePath: disposition], generation: 2
        )
        let missingAfterGrowth = await manager.reconcileAutomaticPlaylistPins(
            [replacementDesired], generation: 2
        )
        XCTAssertEqual(missingAfterGrowth, Set<String>(), "The pinned old artifact must stay available while the larger replacement downloads")
        XCTAssertEqual(try? Data(contentsOf: cacheURL), oldBytes)
        XCTAssertNotNil(manager.cachedURL(for: replacement))
        // 歌曲行的缓存标记同样要把保留中的旧版本算作已离线。
        await manager.refreshOfflineAudioSnapshot(for: replacement)
        XCTAssertTrue(manager.offlineAudioSnapshot(for: replacement).isDownloaded)
        XCTAssertEqual(try? Data(contentsOf: cacheURL), oldBytes)

        _ = await manager.reconcileAutomaticPlaylistPins([], generation: 3)
        await AudioCacheManager.shared.removeEntry(path: relativePath)
        try? FileManager.default.removeItem(at: cacheURL)
    }

    @MainActor
    func testAlwaysDownloadReadsStoredPlaylistRowsBeforeTheVisibleCacheCatchesUp() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseStoredPlaylistRows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: storageDirectory) }
        let library = MusicLibrary(storageDirectory: storageDirectory)
        var original = Song(
            id: "stored-playlist-song", title: "Track", fileFormat: .mp3,
            filePath: "/music/track.mp3", sourceID: "stored-playlist-source", fileSize: 100
        )
        original.revision = "first"
        library.addSongs([original], affectedSourceIDs: [original.sourceID])
        await library.waitForPendingIndex()
        let playlist = library.createPlaylist(name: "Always offline")
        library.add(songIDs: [original.id, "pending:missing"], toPlaylist: playlist.id)
        XCTAssertEqual(library.storedSongs(forPlaylist: playlist.id).map(\.fileSize), [100])

        // 服务器同路径换成更大的文件后重扫：提交当下存储里的行就得是新的，
        // 不能等可见集的整库分组重建。
        var replaced = original
        replaced.fileSize = 200
        replaced.revision = "second"
        library.addSongs([replaced], affectedSourceIDs: [original.sourceID])
        let stored = library.storedSongs(forPlaylist: playlist.id)
        XCTAssertEqual(stored.map(\.fileSize), [200])
        XCTAssertEqual(stored.map(\.revision), ["second"])

        await library.waitForPendingIndex()
        XCTAssertEqual(library.songs(forPlaylist: playlist.id).map(\.fileSize), [200])
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The isolated library did not finish persistence")
        }
    }

    func testOfflineTransferSizePolicyCapsSmallAndUnknownArtifacts() throws {
        let expected: Int64 = 1_024
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(expectedSize: expected),
            expected + 4 * 1_024
        )
        XCTAssertNoThrow(try OfflineTransferSizePolicy.validate(
            actualSize: expected + 4 * 1_024,
            expectedSize: expected
        ))
        XCTAssertThrowsError(try OfflineTransferSizePolicy.validate(
            actualSize: expected + 4 * 1_024 + 1,
            expectedSize: expected
        ))
        XCTAssertThrowsError(try OfflineTransferSizePolicy.validate(
            actualSize: 0,
            expectedSize: 0,
            maximumBytes: 1_024
        ))

        let gib: Int64 = 1_024 * 1_024 * 1_024
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 0,
                cacheLimitBytes: 2 * gib,
                availableDiskBytes: 10 * gib
            ),
            2 * gib
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 0,
                cacheLimitBytes: 0,
                availableDiskBytes: gib
            ),
            gib - AutomaticOfflineDownloadPolicy.diskHeadroomBytes
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 3 * gib,
                cacheLimitBytes: 2 * gib,
                availableDiskBytes: 10 * gib
            ),
            2 * gib
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 0,
                cacheLimitBytes: 0,
                availableDiskBytes: 3 * gib
                    + AutomaticOfflineDownloadPolicy.diskHeadroomBytes,
                otherReservedBytes: 2 * gib
            ),
            gib
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 2 * gib,
                cacheLimitBytes: 3 * gib,
                availableDiskBytes: 3 * gib
                    + AutomaticOfflineDownloadPolicy.diskHeadroomBytes,
                otherReservedBytes: 2 * gib
            ),
            gib
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: 2 * gib,
                cacheLimitBytes: 3 * gib,
                availableDiskBytes: 5 * gib
                    + AutomaticOfflineDownloadPolicy.diskHeadroomBytes,
                otherReservedBytes: 2 * gib,
                otherConfiguredCacheReservedBytes: 0
            ),
            2 * gib + OfflineTransferSizePolicy.oversizeToleranceBytes
        )

        let mib: Int64 = 1_024 * 1_024
        let expectedAtAdmissionBoundary = 100 * mib
        let availableAtAdmissionBoundary = 600 * mib
        XCTAssertEqual(
            AutomaticOfflineDownloadPolicy.eligibility(
                applicationIsActive: true,
                hasDeterminedNetwork: true,
                isReachable: true,
                isExpensive: false,
                isConstrained: false,
                isLowPowerModeEnabled: false,
                hasSeriousThermalPressure: false,
                availableDiskBytes: availableAtAdmissionBoundary,
                expectedDownloadBytes: expectedAtAdmissionBoundary,
                isPlaybackBuffering: false
            ),
            .allowed
        )
        XCTAssertEqual(
            OfflineTransferSizePolicy.maximumAllowedBytes(
                expectedSize: expectedAtAdmissionBoundary,
                cacheLimitBytes: 2 * gib,
                availableDiskBytes: availableAtAdmissionBoundary
            ),
            expectedAtAdmissionBoundary + OfflineTransferSizePolicy.oversizeToleranceBytes
        )
    }

    func testFiniteCacheCapacityRequiresEvictionBelowActiveReservations() {
        let gib: Int64 = 1_024 * 1_024 * 1_024
        XCTAssertFalse(AudioCacheTransferCapacityPolicy.isSatisfied(
            currentSize: gib + gib / 2,
            limitBytes: 2 * gib,
            reservedBytes: gib
        ))
        XCTAssertTrue(AudioCacheTransferCapacityPolicy.isSatisfied(
            currentSize: gib,
            limitBytes: 2 * gib,
            reservedBytes: gib
        ))
        XCTAssertTrue(AudioCacheTransferCapacityPolicy.isSatisfied(
            currentSize: 10 * gib,
            limitBytes: AudioCacheLimitPolicy.unlimitedBytes,
            reservedBytes: gib
        ))
    }

    func testSTRMConnectorMaterializationOnlyAllowsLocalSources() {
        XCTAssertFalse(
            OfflineSTRMConnectorMaterializationPolicy
                .permitsConnectorMaterialization(sourceType: .webdav)
        )
        XCTAssertTrue(
            OfflineSTRMConnectorMaterializationPolicy
                .permitsConnectorMaterialization(sourceType: .local)
        )
        XCTAssertTrue(
            OfflineSTRMConnectorMaterializationPolicy
                .permitsConnectorMaterialization(sourceType: .appleMusicLibrary)
        )
    }

    func testOfflineContentRangeRequiresExactOpenEndedResumeInterval() throws {
        XCTAssertEqual(
            try OfflineHTTPContentRangePolicy.validate(
                header: "bytes 100-199/200",
                expectedStart: 100,
                contentLength: 100,
                maximumBytes: 256
            ),
            OfflineHTTPContentRange(start: 100, end: 199, total: 200)
        )
        XCTAssertThrowsError(try OfflineHTTPContentRangePolicy.validate(
            header: "bytes 0-99/200",
            expectedStart: 100,
            contentLength: 100,
            maximumBytes: 256
        ))
        XCTAssertThrowsError(try OfflineHTTPContentRangePolicy.validate(
            header: "bytes 100-149/200",
            expectedStart: 100,
            contentLength: 50,
            maximumBytes: 256
        ))
        XCTAssertThrowsError(try OfflineHTTPContentRangePolicy.validate(
            header: "bytes 100-299/300",
            expectedStart: 100,
            contentLength: 200,
            maximumBytes: 256
        ))
    }

    func testSignedURLRetryDoesNotTurnCancellationOrTransportFailureIntoASecondRequest() {
        XCTAssertTrue(OfflineDirectDownloadRetryPolicy.shouldRefreshSignedURL(
            after: CloudDriveError.apiError(403, "expired")
        ))
        XCTAssertFalse(OfflineDirectDownloadRetryPolicy.shouldRefreshSignedURL(
            after: URLError(.cancelled)
        ))
        XCTAssertFalse(OfflineDirectDownloadRetryPolicy.shouldRefreshSignedURL(
            after: URLError(.timedOut)
        ))
    }

    func testAudioCacheScopeAdoptsOnlyKnownLegacyUpgradeCandidates() {
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: nil,
                currentSignature: "scope-a",
                legacyAdoptionAllowed: true
            ),
            .adoptLegacy
        )
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: nil,
                currentSignature: "scope-a",
                legacyAdoptionAllowed: false
            ),
            .quarantineExisting
        )
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: "scope-b",
                currentSignature: "scope-a",
                legacyAdoptionAllowed: true
            ),
            .quarantineExisting
        )
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: "scope-a",
                currentSignature: "scope-a",
                legacyAdoptionAllowed: false
            ),
            .allowExisting
        )
        // Adding a public address to a NAS source moves the full scope but not
        // the credential scope: the downloaded bytes stay.
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: "scope-a",
                currentSignature: "scope-b",
                legacyAdoptionAllowed: false,
                recordedCredentialSignature: "credentials-a",
                currentCredentialSignature: "credentials-a"
            ),
            .adoptRouteChange
        )
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: "scope-a",
                currentSignature: "scope-b",
                legacyAdoptionAllowed: false,
                recordedCredentialSignature: "credentials-a",
                currentCredentialSignature: "credentials-b"
            ),
            .quarantineExisting
        )
        // Bytes with no recorded scope were never proved to belong to this
        // account; a matching credential scope must not adopt them.
        XCTAssertEqual(
            SourceAudioCacheScopePolicy.reconciliation(
                recordedSignature: nil,
                currentSignature: "scope-b",
                legacyAdoptionAllowed: false,
                recordedCredentialSignature: "credentials-a",
                currentCredentialSignature: "credentials-a"
            ),
            .quarantineExisting
        )
        XCTAssertFalse(SourceAudioCacheScopePolicy.allowsRead(
            sourceID: "source",
            validatedSourceIDs: [],
            blockedSourceIDs: []
        ))
        XCTAssertFalse(SourceAudioCacheScopePolicy.allowsRead(
            sourceID: "source",
            validatedSourceIDs: ["source"],
            blockedSourceIDs: ["source"]
        ))
        XCTAssertTrue(SourceAudioCacheScopePolicy.allowsRead(
            sourceID: "source",
            validatedSourceIDs: ["source"],
            blockedSourceIDs: []
        ))
    }

    func testSourceScopeQuarantinePreservesBytesOutsideActiveCache() async throws {
        let sourceID = "scope-quarantine-\(UUID().uuidString)"
        let relativePath = "\(sourceID)/track.flac"
        let caches = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let activeSourceDirectory = caches
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
        let quarantineSourceDirectory = caches
            .appendingPathComponent("primuse_audio_cache_quarantine", isDirectory: true)
            .appendingPathComponent(sourceID, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: activeSourceDirectory)
            try? FileManager.default.removeItem(at: quarantineSourceDirectory)
        }

        try FileManager.default.createDirectory(
            at: activeSourceDirectory,
            withIntermediateDirectories: true
        )
        let expected = Data("preserve cached audio".utf8)
        try expected.write(to: activeSourceDirectory.appendingPathComponent("track.flac"))
        await AudioCacheManager.shared.recordAccess(path: relativePath)
        await AudioCacheManager.shared.pin(
            path: relativePath,
            byteCount: Int64(expected.count)
        )

        let generation = Int.random(in: 1...Int.max)
        let beganQuarantine = await AudioCacheManager.shared.beginSourcePurge(
            prefix: "\(sourceID)/",
            generation: generation
        )
        XCTAssertTrue(beganQuarantine)
        let quarantined = await AudioCacheManager.shared.quarantineSourceCacheDirectoryIfReady(
            prefix: "\(sourceID)/",
            generation: generation,
            recordedSignature: "scope-a",
            replacementSignature: "scope-b"
        )
        XCTAssertTrue(quarantined)
        await AudioCacheManager.shared.endSourcePurge(
            prefix: "\(sourceID)/",
            generation: generation
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: activeSourceDirectory.path))
        let records = try FileManager.default.contentsOfDirectory(
            at: quarantineSourceDirectory,
            includingPropertiesForKeys: nil
        )
        let record = try XCTUnwrap(records.first)
        let preservedURL = record
            .appendingPathComponent("payload", isDirectory: true)
            .appendingPathComponent("track.flac")
        XCTAssertEqual(try Data(contentsOf: preservedURL), expected)
        let snapshot = await AudioCacheManager.shared.snapshot(
            path: relativePath,
            fileExists: false,
            byteCount: nil
        )
        XCTAssertEqual(snapshot, .notCached)
    }

    /// 开机后第一次解锁前被后台拉起时作用域记录读不出来。读不出来不能当成
    /// 换了账号去隔离整个源, 要等读得到了再比对。
    @MainActor
    func testUnreadableScopeStateDefersValidationInsteadOfQuarantining() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Scope fixture", type: .navidrome)
        let song = Song(id: UUID().uuidString, title: "Scope fixture", fileFormat: .flac,
                        filePath: "/songs/fixture.flac", sourceID: source.id, fileSize: 128)
        let caches = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let sourceDirectory = caches
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(source.id, isDirectory: true)
        let quarantineDirectory = caches
            .appendingPathComponent("primuse_audio_cache_quarantine", isDirectory: true)
            .appendingPathComponent(source.id, isDirectory: true)
        let scopeStateURL = FileManager.default
            .primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("audio_cache_source_scopes.json")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: scopeStateURL.path
            )
            try? FileManager.default.removeItem(at: sourceDirectory)
            try? FileManager.default.removeItem(at: quarantineDirectory)
        }

        // 上次运行留下的作用域记录与缓存文件。只建一个实例: 两个实例共用缓存
        // 管理器的清理代际, 第二个会先被那道门挡住, 测不到隔离。
        var signatures = (try? JSONDecoder().decode(
            [String: String].self,
            from: Data(contentsOf: scopeStateURL)
        )) ?? [:]
        signatures[source.id] = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        try FileManager.default.createDirectory(
            at: scopeStateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(signatures).write(to: scopeStateURL, options: .atomic)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let cachedURL = sourceDirectory.appendingPathComponent("fixture.flac")
        try Data(repeating: 7, count: 128).write(to: cachedURL)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: scopeStateURL.path
        )
        XCTAssertThrowsError(try Data(contentsOf: scopeStateURL))
        let relaunched = SourceManager(sourcesProvider: { [source] }, songsProvider: { [song] })
        let validatedWhileUnreadable = await relaunched.prepareAutomaticOfflineDownload(
            song: song,
            forceRedownload: false
        )
        XCTAssertFalse(validatedWhileUnreadable)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory.path))

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: scopeStateURL.path
        )
        let readableDeadline = Date().addingTimeInterval(5)
        while !(await relaunched.prepareAutomaticOfflineDownload(song: song, forceRedownload: false)) {
            guard Date() < readableDeadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineDirectory.path))
    }

    func testSourcePurgeGateRejectsLateOlderGenerationAndNewLeases() async {
        let prefix = "scope-gate-\(UUID().uuidString)/"
        let path = prefix + "song.flac"
        await AudioCacheManager.shared.endSourcePurge(prefix: prefix, generation: 2)
        let lateBegin = await AudioCacheManager.shared.beginSourcePurge(
            prefix: prefix,
            generation: 1
        )
        XCTAssertFalse(lateBegin)
        let currentBegin = await AudioCacheManager.shared.beginSourcePurge(
            prefix: prefix,
            generation: 3
        )
        XCTAssertTrue(currentBegin)
        let blockedLease = await AudioCacheManager.shared.acquirePathFamilyLease(path: path)
        XCTAssertNil(blockedLease)

        await AudioCacheManager.shared.endSourcePurge(prefix: prefix, generation: 4)
        let allowedLease = await AudioCacheManager.shared.acquirePathFamilyLease(path: path)
        XCTAssertNotNil(allowedLease)
        if let allowedLease {
            await AudioCacheManager.shared.releasePathFamilyLease(allowedLease)
        }
    }

    func testAlwaysDownloadScopeIdentityIgnoresScanDirectorySelection() throws {
        var source = MusicSource(
            id: "source",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "user"
        )
        source.extraConfig = String(
            data: try JSONEncoder().encode(["/Music/A"]),
            encoding: .utf8
        )
        let first = MusicSourceScopeFingerprint.make(
            for: source,
            directories: nil,
            includeSourceID: true
        )
        source.extraConfig = String(
            data: try JSONEncoder().encode(["/Music/B"]),
            encoding: .utf8
        )
        let second = MusicSourceScopeFingerprint.make(
            for: source,
            directories: nil,
            includeSourceID: true
        )

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(
            MusicSourceScopeFingerprint.make(
                for: source,
                directories: ["/Music/A"],
                includeSourceID: true
            ),
            MusicSourceScopeFingerprint.make(
                for: source,
                directories: ["/Music/B"],
                includeSourceID: true
            )
        )
    }

    func testSourceSecurityRevisionChangesCredentialScopeWithoutUsingSecretMaterial() {
        let source = MusicSource(
            id: "security-revision-source",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "user"
        )

        let first = MusicSourceSecurityRevision.scopedFingerprint(
            for: source,
            revision: 41
        )
        let second = MusicSourceSecurityRevision.scopedFingerprint(
            for: source,
            revision: 42
        )

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(
            first,
            MusicSourceSecurityRevision.scopedFingerprint(
                for: source,
                revision: 41
            )
        )
    }

    @MainActor
    func testOnlyCredentialRefreshAdvancesSourceSecurityRevision() async throws {
        let sourceID = "security-refresh-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Local",
            type: .local,
            basePath: "/tmp",
            modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })
        let initial = try XCTUnwrap(
            MusicSourceSecurityRevision.revision(for: sourceID)
        )

        await manager.refreshConnector(for: sourceID)
        XCTAssertEqual(MusicSourceSecurityRevision.revision(for: sourceID), initial)

        try manager.credentialsWillChange(for: sourceID)
        XCTAssertEqual(
            MusicSourceSecurityRevision.revision(for: sourceID),
            initial + 1
        )
        MusicSourceSecurityRevision.reloadPersistedStateForTesting()
        XCTAssertEqual(
            MusicSourceSecurityRevision.revision(for: sourceID),
            initial + 1
        )
        XCTAssertTrue(
            manager.connector(for: source) is NoAvailableConnectionSourceConnector
        )
        await manager.refreshConnector(for: sourceID)
        XCTAssertTrue(
            manager.connector(for: source) is NoAvailableConnectionSourceConnector
        )

        manager.credentialsChangeOutcomeUncertain(for: sourceID)
        try manager.credentialsWillChange(for: sourceID)
        XCTAssertEqual(
            MusicSourceSecurityRevision.revision(for: sourceID),
            initial + 2
        )
        XCTAssertTrue(
            manager.connector(for: source) is NoAvailableConnectionSourceConnector
        )

        try manager.credentialsDidChange(for: sourceID)
        // 凭据真的换过: 调用方显式 force, 和视图层保存密码后的调用一致。
        await manager.refreshConnector(for: sourceID, force: true)
        XCTAssertFalse(
            manager.connector(for: source) is NoAvailableConnectionSourceConnector
        )
        await manager.disconnectAll()
    }

    /// 只改显示名这类保存不能掐掉正在播放的流: refreshConnector 默认先比对
    /// 作用域指纹, 只有明确 force 的调用方 (重新认证 / 改连接字段) 才推进
    /// stream epoch 并退休连接器。
    @MainActor
    func testNonSecurityConnectorRefreshKeepsActiveStream() async throws {
        let sourceID = "refresh-scope-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Local",
            type: .local,
            basePath: "/tmp",
            modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })

        // 先让管理器读到这个源的权威指纹。
        await manager.refreshConnector(for: sourceID, force: true)

        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)
        await manager.refreshConnector(for: sourceID)
        XCTAssertTrue(
            CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: sourceID, ticket: ticket)
        )

        await manager.refreshConnector(for: sourceID, force: true)
        XCTAssertFalse(
            CloudPlaybackSource.isStreamEpochTicketCurrent(sourceID: sourceID, ticket: ticket)
        )
        await manager.disconnectAll()
    }

    @MainActor
    func testProvenUnchangedCredentialWriteAbortsPendingRevision() async throws {
        let sourceID = "security-abort-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Local",
            type: .local,
            basePath: "/tmp",
            modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })
        let initial = try XCTUnwrap(
            MusicSourceSecurityRevision.revision(for: sourceID)
        )

        try manager.credentialsWillChange(for: sourceID)
        XCTAssertEqual(
            MusicSourceSecurityRevision.revision(for: sourceID),
            initial + 1
        )
        try manager.credentialsDidNotChange(for: sourceID)
        XCTAssertEqual(
            MusicSourceSecurityRevision.revision(for: sourceID),
            initial
        )
        await manager.refreshConnector(for: sourceID)
        XCTAssertFalse(
            manager.connector(for: source) is NoAvailableConnectionSourceConnector
        )
        await manager.disconnectAll()
    }

    func testSourceCacheNamespaceSurvivesSecurityStateReload() throws {
        let sourceID = "security-namespace-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            username: "listener"
        )
        let fingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)

        try MusicSourceSecurityRevision.registerCacheNamespace(
            sourceID: sourceID,
            scopedFingerprint: fingerprint
        )
        MusicSourceSecurityRevision.reloadPersistedStateForTesting()

        XCTAssertEqual(
            MusicSourceSecurityRevision.cacheNamespace(for: sourceID),
            MusicSourceSecurityRevision.cacheNamespace(
                scopedFingerprint: fingerprint
            )
        )
    }

    func testCredentialRotationInvalidatesPreResolutionStreamEpoch() {
        let sourceID = "stream-epoch-\(UUID().uuidString)"
        let ticket = CloudPlaybackSource.streamEpochTicket(sourceID: sourceID)

        CloudPlaybackSource.cancelSessions(sourceID: sourceID)

        XCTAssertFalse(
            CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: sourceID,
                ticket: ticket
            )
        )
    }

    func testConnectorPendingValidationAcceptsOnlyNewSourceRevision() {
        let old = Date(timeIntervalSinceReferenceDate: 100)
        let current = Date(timeIntervalSinceReferenceDate: 101)

        XCTAssertTrue(SourceConnectorScopePolicy.canEstablishDuringPendingValidation(
            previousModifiedAt: nil,
            requestedModifiedAt: old
        ))
        XCTAssertTrue(SourceConnectorScopePolicy.canEstablishDuringPendingValidation(
            previousModifiedAt: old,
            requestedModifiedAt: current
        ))
        XCTAssertFalse(SourceConnectorScopePolicy.canEstablishDuringPendingValidation(
            previousModifiedAt: old,
            requestedModifiedAt: old
        ))
        XCTAssertFalse(SourceConnectorScopePolicy.canEstablishDuringPendingValidation(
            previousModifiedAt: current,
            requestedModifiedAt: old
        ))
    }

    @MainActor
    func testNewlyAddedSourceCanCreateConnectorImmediatelyAfterNotification() async {
        let sourceID = "connector-add-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID,
            name: "Local",
            type: .local,
            basePath: "/tmp",
            modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })

        NotificationCenter.default.post(
            name: .primuseSourcesDidChange,
            object: nil,
            userInfo: ["ids": [sourceID]]
        )
        let connector = manager.connector(for: source)

        XCTAssertFalse(connector is NoAvailableConnectionSourceConnector)
        await manager.disconnectAll()
    }

    @MainActor
    func testDirectoryBrowsingUsesAccountLinkedSourceAfterSecurityInvalidation() async {
        let sourceID = "directory-account-link-\(UUID().uuidString)"
        let presentedSource = MusicSource(
            id: sourceID,
            name: "Baidu",
            type: .baiduPan,
            modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        var linkedSource = presentedSource
        linkedSource.cloudAccountID = "baidu-account"
        linkedSource.modifiedAt = Date(timeIntervalSinceReferenceDate: 101)
        let manager = SourceManager(sourcesProvider: { [linkedSource] in [linkedSource] })

        _ = manager.connector(for: presentedSource)
        NotificationCenter.default.post(
            name: .primuseSourcesDidChange,
            object: nil,
            userInfo: [
                "ids": [sourceID],
                "scopeFingerprints": [
                    sourceID: MusicSourceSecurityRevision.scopedFingerprint(for: linkedSource),
                ],
            ]
        )

        XCTAssertTrue(
            manager.connector(for: presentedSource) is NoAvailableConnectionSourceConnector
        )
        let resolved = await manager.connectorForDirectoryBrowsing(
            fallback: presentedSource
        )
        XCTAssertEqual(resolved.source.cloudAccountID, linkedSource.cloudAccountID)
        XCTAssertFalse(resolved.connector is NoAvailableConnectionSourceConnector)
        await manager.disconnectAll()
    }

    @MainActor
    func testDirectoryConnectorLookupDoesNotPublishInternalCacheMutations() async {
        let sourceTypes: [MusicSourceType] = [
            .smb, .webdav, .ftp, .sftp, .nfs, .qnap, .ugreen, .fnos, .s3,
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime, .pan115,
            .pan123, .guangya, .pcloud,
        ]

        for sourceType in sourceTypes {
            let source = MusicSource(
                id: "directory-observation-\(sourceType.rawValue)-\(UUID().uuidString)",
                name: sourceType.displayName,
                type: sourceType,
                host: "source.invalid",
                useSsl: false,
                username: "",
                basePath: "/music",
                shareName: "music",
                exportPath: "/music",
                authType: .none,
                modifiedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
            let manager = SourceManager(sourcesProvider: { [source] in [source] })
            _ = manager.connector(for: source)

            let unexpectedInvalidation = expectation(
                description: "connector cache invalidated \(sourceType.rawValue) observation"
            )
            unexpectedInvalidation.isInverted = true
            withObservationTracking {
                _ = manager.connector(for: source)
            } onChange: {
                unexpectedInvalidation.fulfill()
            }

            await manager.removeConnector(for: source.id)
            await fulfillment(of: [unexpectedInvalidation], timeout: 0.05)
            await manager.disconnectAll()
        }
    }

    func testValidationErrorsThatApplyToWholeEndpointUseSourceCooldown() {
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                OfflineTransferValidationError.invalidContentRange
            ),
            .sourceUnavailable
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                OfflineTransferValidationError.oversized(actual: 2, maximum: 1)
            ),
            .sourceUnavailable
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                OfflineTransferValidationError.insufficientCapacity(required: 2, available: 1)
            ),
            .resourceDeferred
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                OfflineTransferValidationError.incomplete(actual: 1, expected: 2)
            ),
            .transient
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                OfflineTransferValidationError.invalidChunk(actual: 1, expected: 2)
            ),
            .transient
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                AutomaticOfflineTransferDeferralError.unboundedAutomaticTransfer
            ),
            .sourceUnavailable
        )
        XCTAssertEqual(
            AutomaticOfflineFailureClassifier.classify(
                AutomaticOfflineTransferDeferralError.artifactLeased
            ),
            .transient
        )
        XCTAssertTrue(AutomaticOfflineFailureKind.sourceUnavailable.requiresSourceCooldown)
        XCTAssertTrue(AutomaticOfflineFailureKind.resourceDeferred.requiresSourceCooldown)
    }

    func testContentChangeKeepsDurableAutomaticPinAsRefreshFallback() async {
        let path = "content-refresh-\(UUID().uuidString)/song.flac"
        await AudioCacheManager.shared.pin(
            path: path,
            byteCount: 1_024,
            forPlaylistIDs: ["playlist"]
        )
        let persisted = await AudioCacheManager.shared
            .automaticPlaylistPinnedRelativePaths(matching: [path])
        XCTAssertEqual(persisted, [path])
        XCTAssertEqual(
            AutomaticOfflineContentChangePolicy.protectedPaths(
                candidates: [path],
                livePlaylistPaths: [],
                persistedPlaylistPaths: persisted,
                blockedUntrustedPaths: []
            ),
            [path]
        )
        XCTAssertTrue(
            AutomaticOfflineContentChangePolicy.protectedPaths(
                candidates: [path],
                livePlaylistPaths: [path],
                persistedPlaylistPaths: persisted,
                blockedUntrustedPaths: [path]
            ).isEmpty
        )
        await AudioCacheManager.shared.removeEntry(path: path)
    }

    func testConnectorCacheRejectsPreviousAccountFingerprintAndPendingWindow() {
        XCTAssertTrue(SourceConnectorScopePolicy.canReuse(
            cachedFingerprint: "scope-b",
            requestedFingerprint: "scope-b",
            requiredFingerprint: "scope-b",
            validationPending: false
        ))
        XCTAssertFalse(SourceConnectorScopePolicy.canReuse(
            cachedFingerprint: "scope-a",
            requestedFingerprint: "scope-a",
            requiredFingerprint: "scope-b",
            validationPending: false
        ))
        XCTAssertFalse(SourceConnectorScopePolicy.canReuse(
            cachedFingerprint: "scope-b",
            requestedFingerprint: "scope-b",
            requiredFingerprint: "scope-b",
            validationPending: true
        ))
    }

    func testBoundedHTTPSRedirectTargetCannotExceedDownloadLimit() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineBoundedDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://redirect-target.invalid/audio")!)
        OfflineBoundedDownloadURLProtocol.configure(body: Data(repeating: 0x41, count: 5))
        let before = Self.boundedDownloadTemporaryFiles()

        do {
            let result = try await TrustedHTTPTransport.download(
                for: request,
                session: session,
                maximumRangedBodyBytes: 4,
                wholeResponsePrefixLimit: nil
            )
            try? FileManager.default.removeItem(at: result.0)
            XCTFail("Expected the redirected HTTPS body limit to reject the response")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        XCTAssertEqual(Self.boundedDownloadTemporaryFiles(), before)
    }

    func testStreamingDownloadSessionControlCancelsLateInstalledTaskAndWaits() async {
        let control = StreamingDownloadSessionControl()
        let probe = StreamingDownloadCancellationProbe()
        control.cancel()

        let task = Task {
            defer { control.finish() }
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await probe.markCancelled()
            }
        }
        control.install(task)
        await control.waitForTermination()

        let wasCancelled = await probe.wasCancelled
        XCTAssertTrue(wasCancelled)
    }

    func testStagedSourceCacheDeletionPreservesReplacementDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimuseSourceCacheDeletionTests-\(UUID().uuidString)",
            isDirectory: true
        )
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        try Data("old".utf8).write(
            to: sourceDirectory.appendingPathComponent("old.cache")
        )
        let nested = sourceDirectory.appendingPathComponent("nested/deeper", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: nested.appendingPathComponent("old.cache"))
        let outside = root.appendingPathComponent("retained", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let retained = outside.appendingPathComponent("keep.cache")
        try Data("retained".utf8).write(to: retained)
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: root) }

        let staged = SourceManager.stageCacheDirectoriesForDeletion([sourceDirectory])
        XCTAssertEqual(staged.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDirectory.path))

        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true
        )
        let replacement = sourceDirectory.appendingPathComponent("new.cache")
        try Data("new".utf8).write(to: replacement)

        await SourceManager.deleteStagedCacheDirectories(staged)

        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged[0].path))
    }

    /// 清缓存的枚举 + 删除必须真的不占主 actor (nonisolated static 只是编译期
    /// 护栏, 这里要的是运行期的行为证据), 并且跳过 pinned 与在途文件: 正在
    /// 播放的 `.partial` 与正在下载的 `.offline` 被删掉不会让写入端退出, 只会
    /// 让这首歌之后每次读都 miss、离线任务报错变红。
    ///
    /// 不能用 `Thread.isMainThread` 判断: 它在异步上下文里不可用, 而且挂起点
    /// 之后的线程本来就和任务隔离域不是一回事。这里改成量真正的契约 —— 删除
    /// 进行期间主 actor 必须仍然能被调度。主 actor 上先挂一个心跳任务, 删除跑
    /// 在游离任务上; 如果删除占着主 actor, 心跳一次都推进不了。
    func testClearAudioCacheHelperSkipsPinnedAndInFlightFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimuseAudioCacheClearTests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let basePath = root.appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let sourceDirectory = basePath.appendingPathComponent("source-a", isDirectory: true)
        let smbDirectory = root.appendingPathComponent("primuse_smb_cache", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: smbDirectory, withIntermediateDirectories: true)

        // 多放一些可删文件, 让删除有真实的工作量, 心跳才有可观测的窗口。
        var bulkRemovable: [URL] = []
        for index in 0..<300 {
            let url = sourceDirectory.appendingPathComponent("bulk-\(index).cache")
            try Data(repeating: 3, count: 4096).write(to: url)
            bulkRemovable.append(url)
        }

        let removable = sourceDirectory.appendingPathComponent("gone.cache")
        let pinned = sourceDirectory.appendingPathComponent("pinned.cache")
        let streaming = sourceDirectory.appendingPathComponent("live.flac.partial")
        let staleStreaming = sourceDirectory.appendingPathComponent("stale.flac.partial")
        let offline = sourceDirectory.appendingPathComponent("download.flac.offline")
        let smbFile = smbDirectory.appendingPathComponent("scratch.tmp")
        for url in [removable, pinned, streaming, staleStreaming, offline, smbFile] {
            try Data(repeating: 7, count: 1024).write(to: url)
        }

        let heartbeat = await MainActorHeartbeat()
        let ticker = Task { @MainActor in await heartbeat.run() }

        let outcome = await Task.detached(priority: .utility) { () async -> (Int64, Int) in
            let result = await SourceManager.removeUnpinnedAudioCacheFiles(
                dirs: [basePath, smbDirectory],
                basePath: basePath,
                removableDirPaths: [smbDirectory.path],
                pinnedRelativePaths: ["source-a/pinned.cache"],
                protectedAbsolutePaths: [streaming.path, offline.path]
            )
            return (result.freedBytes, result.failedCount)
        }.value

        await heartbeat.stop()
        await ticker.value
        let ticks = await heartbeat.ticks
        XCTAssertGreaterThan(
            ticks, 0,
            "删除期间主 actor 一次都没被调度到, 说明这段阻塞的文件操作占了主 actor"
        )
        XCTAssertGreaterThan(outcome.0, 0)
        XCTAssertEqual(outcome.1, 0)
        for url in bulkRemovable {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: streaming.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: offline.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: removable.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleStreaming.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: smbDirectory.path))
    }

    /// 临时目录整删是「文件都删光了」之后的收尾。只要本轮跳过了在途文件,
    /// 就不能再递归删掉整个目录, 否则跳过等于没跳过。
    func testClearAudioCacheHelperKeepsTemporaryDirectoryHoldingProtectedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimuseAudioCacheClearKeepTests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let basePath = root.appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let smbDirectory = root.appendingPathComponent("primuse_smb_cache", isDirectory: true)
        try FileManager.default.createDirectory(at: basePath, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: smbDirectory, withIntermediateDirectories: true)
        let live = smbDirectory.appendingPathComponent("live.flac.partial")
        try Data(repeating: 3, count: 512).write(to: live)

        let failed = await Task.detached(priority: .utility) { () async -> Int in
            await SourceManager.removeUnpinnedAudioCacheFiles(
                dirs: [basePath, smbDirectory],
                basePath: basePath,
                removableDirPaths: [smbDirectory.path],
                pinnedRelativePaths: [],
                protectedAbsolutePaths: [live.path]
            ).failedCount
        }.value

        XCTAssertEqual(failed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }

    func testPurgePartialHelperKeepsInFlightStagingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimusePartialPurgeTests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let basePath = root.appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let sourceDirectory = basePath.appendingPathComponent("source-a", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)

        let completed = sourceDirectory.appendingPathComponent("done.flac")
        let stalePartial = sourceDirectory.appendingPathComponent("stale.flac.partial")
        let staleMarker = sourceDirectory.appendingPathComponent("stale.flac.partial.prewarmed")
        let staleOffline = sourceDirectory.appendingPathComponent("stale.flac.offline")
        let livePartial = sourceDirectory.appendingPathComponent("live.flac.partial")
        let liveOffline = sourceDirectory.appendingPathComponent("live.flac.offline")
        for url in [completed, stalePartial, staleMarker, staleOffline, livePartial, liveOffline] {
            try Data(repeating: 5, count: 1024).write(to: url)
        }

        let result = await Task.detached(priority: .utility) { () async -> (Int64, Int) in
            let purged = await SourceManager.removePartialFiles(
                basePath: basePath,
                protectedAbsolutePaths: [livePartial.path, liveOffline.path]
            )
            return (purged.freedBytes, purged.failedCount)
        }.value

        XCTAssertGreaterThan(result.0, 0)
        XCTAssertEqual(result.1, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: livePartial.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveOffline.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePartial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleMarker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleOffline.path))
    }

    /// 后台自动缓存的「整文件」模式写的是同一份 `<canonical>.offline`, 却只
    /// 登记在 `backgroundAudioCacheTasks` 里。保护集只看 `offlineDownloadTasks`
    /// 的话, 「清理半成品」会在预热跑到一半时 unlink 掉暂存文件, 下一个
    /// chunk 重开 FileHandle 直接 ENOENT。
    func testProtectedInFlightPathsCoverBackgroundPrewarmStagingFiles() {
        let basePath = URL(
            fileURLWithPath: "/tmp/primuse-protected-in-flight",
            isDirectory: true
        )
        let sessionPartial = basePath
            .appendingPathComponent("source-a/playing.flac.partial").path
        let offlineTaskKey = "source-a/manual.flac"
        let backgroundTaskKey = "source-b/prewarm.flac"

        let protectedPaths = SourceManager.protectedInFlightAudioCachePaths(
            basePath: basePath,
            sessionPaths: [sessionPartial],
            offlineDownloadTaskKeys: [offlineTaskKey],
            backgroundAudioCacheTaskKeys: [backgroundTaskKey]
        )

        func stagingPath(_ taskKey: String, suffix: String = "") -> String {
            basePath.appendingPathComponent(taskKey).path + suffix + ".offline"
        }
        XCTAssertTrue(protectedPaths.contains(sessionPartial))
        XCTAssertTrue(
            protectedPaths.contains(sessionPartial + CloudPlaybackSource.prewarmMarkerSuffix)
        )
        XCTAssertTrue(protectedPaths.contains(stagingPath(offlineTaskKey)))
        XCTAssertTrue(protectedPaths.contains(stagingPath(offlineTaskKey, suffix: ".refresh")))
        XCTAssertTrue(protectedPaths.contains(stagingPath(backgroundTaskKey)))
        XCTAssertTrue(protectedPaths.contains(stagingPath(backgroundTaskKey, suffix: ".refresh")))
        XCTAssertFalse(protectedPaths.contains(stagingPath("source-a/idle.flac")))
    }

    /// 清缓存在后台要跑好几秒, 期间主 actor 完全可以开新的 streaming session
    /// 或让一次离线下载 pin 成功。删除必须按批复核保护集: 复核之后才受保护
    /// 的文件要留下, 而且不能算成「删除失败」吓用户。
    func testClearAudioCacheHelperRevalidatesProtectionBetweenBatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimuseAudioCacheRevalidateTests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let basePath = root.appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let sourceDirectory = basePath.appendingPathComponent("source-a", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)

        var files: [URL] = []
        for index in 0..<3 {
            let url = sourceDirectory.appendingPathComponent("track-\(index).cache")
            try Data(repeating: 4, count: 1024).write(to: url)
            files.append(url)
        }
        let everyPath = Set(files.map(\.path))
        let probe = AudioCacheProtectionRefreshProbe()

        let result = await Task.detached(priority: .utility) { () async -> (Int64, Int) in
            let outcome = await SourceManager.removeUnpinnedAudioCacheFiles(
                dirs: [basePath],
                basePath: basePath,
                removableDirPaths: [],
                pinnedRelativePaths: [],
                protectedAbsolutePaths: [],
                batchSize: 1,
                refreshProtection: {
                    // 第一批删完之后主 actor 又开了播放 / pin: 剩下的全部受保护。
                    let call = await probe.record()
                    let refreshed: Set<String> = call > 1 ? everyPath : []
                    return (pinned: [], protected: refreshed)
                }
            )
            return (outcome.freedBytes, outcome.failedCount)
        }.value

        XCTAssertGreaterThan(result.0, 0)
        XCTAssertEqual(result.1, 0)
        let survivors = files.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(survivors.count, 2)
        let refreshCount = await probe.count
        XCTAssertEqual(refreshCount, 3)
    }

    /// 「清理半成品」同样要按批复核 —— 点下按钮之后才开始播的那首歌, 它的
    /// `.partial` 不能被这一轮删掉。
    func testPurgePartialHelperRevalidatesProtectionBetweenBatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PrimusePartialPurgeRevalidateTests-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let basePath = root.appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let sourceDirectory = basePath.appendingPathComponent("source-a", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)

        var partials: [URL] = []
        for index in 0..<3 {
            let url = sourceDirectory.appendingPathComponent("track-\(index).flac.partial")
            try Data(repeating: 6, count: 1024).write(to: url)
            partials.append(url)
        }
        let everyPath = Set(partials.map(\.path))
        let probe = AudioCacheProtectionRefreshProbe()

        let failed = await Task.detached(priority: .utility) { () async -> Int in
            await SourceManager.removePartialFiles(
                basePath: basePath,
                protectedAbsolutePaths: [],
                batchSize: 1,
                refreshProtection: {
                    let call = await probe.record()
                    let refreshed: Set<String> = call > 1 ? everyPath : []
                    return (pinned: [], protected: refreshed)
                }
            ).failedCount
        }.value

        XCTAssertEqual(failed, 0)
        let survivors = partials.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(survivors.count, 2)
    }

    /// 整源清理必须在主 actor 上只做一次 rename, 递归删除交给后台。
    @MainActor
    func testPurgeAudioCacheStagesDirectoryBeforeDeleting() async throws {
        let sourceID = "purge-staging-\(UUID().uuidString)"
        let cacheRoot = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
        let sourceDirectory = cacheRoot.appendingPathComponent(sourceID, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        for index in 0..<64 {
            try Data(repeating: 1, count: 256).write(
                to: sourceDirectory.appendingPathComponent("track-\(index).flac")
            )
        }

        let manager = SourceManager(sourcesProvider: { [] })
        manager.deleteSourceCaches(sourceID: sourceID)

        // rename 是同步完成的: 调用返回时规范目录已经离开命名空间。
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDirectory.path))

        func stagedEntries() -> [String] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot.path)) ?? []
            return names.filter { $0.hasPrefix(".primuse-deleting-\(sourceID)") }
        }
        let deadline = Date().addingTimeInterval(10)
        while !stagedEntries().isEmpty, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(stagedEntries().isEmpty)
    }

    /// 停用一个源必须停掉它名下的整源离线批量, 而不是只取消扫描:
    /// 此前用户在蜂窝网下关掉源, 剩余歌曲仍会一首接一首继续下载。
    @MainActor
    func testDisablingSourceCancelsWholeSourceOfflineBatch() async throws {
        let sourceID = "offline-disable-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID, name: "Disable fixture", type: .webdav,
            host: "nas.invalid", authType: .none
        )
        let songs = (0..<6).map { index in
            Song(
                id: "\(sourceID)-\(index)", title: "Song \(index)",
                fileFormat: .flac, filePath: "/music/song-\(index).flac",
                sourceID: sourceID, fileSize: 4_096
            )
        }
        let connector = SuspendingOfflineConnector(sourceID: sourceID)
        let manager = SourceManager(
            sourcesProvider: { [source] },
            songsProvider: { songs },
            connectorFactory: { _ in connector }
        )
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                    .appendingPathComponent("primuse_audio_cache", isDirectory: true)
                    .appendingPathComponent(sourceID, isDirectory: true)
            )
        }
        // 先把 audio cache scope 校验推到完成, 否则每首歌都会在触到
        // connector 之前就以 sourceUnavailable 结束。
        await manager.ensureOfflineAudioSnapshot(for: songs[0])

        let batch = Task { @MainActor in
            await manager.downloadSourceForOffline(sourceID: sourceID, songs: songs)
        }
        var started = 0
        let deadline = Date().addingTimeInterval(5)
        while started == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            started = await connector.connectAttempts
        }
        guard started > 0 else {
            batch.cancel()
            _ = await batch.value
            throw XCTSkip("离线下载在本环境没有走到 connector, 无法验证取消传播")
        }
        XCTAssertTrue(manager.activeOfflineSourceCacheSourceIDs.contains(sourceID))

        manager.sourceAvailabilityDidChange(sourceID: sourceID, isEnabled: false)

        let result = await batch.value
        XCTAssertEqual(result.completedCount, 0)
        XCTAssertFalse(manager.activeOfflineSourceCacheSourceIDs.contains(sourceID))
        let cancelled = await connector.cancelledCount
        XCTAssertGreaterThan(cancelled, 0)
        // 取消之后不再排新的歌: 并发上限是 2, 不应该把 6 首都跑一遍。
        let attempts = await connector.connectAttempts
        XCTAssertLessThan(attempts, songs.count)
    }

    /// 同一个源第二次「整源缓存」是替换语义 (UI 直接丢掉上一轮的 run):
    /// 旧那一轮必须被取消并排空, 否则它脱离登记表继续下载, 停用源也停不掉;
    /// 同时旧 run 收尾不能提前抹掉「正在缓存」状态, 新那一轮还在跑。
    @MainActor
    func testSecondSourceOfflineBatchReplacesRunningBatch() async throws {
        let sourceID = "offline-replace-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID, name: "Replace fixture", type: .webdav,
            host: "nas.invalid", authType: .none
        )
        let songs = (0..<6).map { index in
            Song(
                id: "\(sourceID)-\(index)", title: "Song \(index)",
                fileFormat: .flac, filePath: "/music/song-\(index).flac",
                sourceID: sourceID, fileSize: 4_096
            )
        }
        let connector = SuspendingOfflineConnector(sourceID: sourceID)
        let manager = SourceManager(
            sourcesProvider: { [source] },
            songsProvider: { songs },
            connectorFactory: { _ in connector }
        )
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                    .appendingPathComponent("primuse_audio_cache", isDirectory: true)
                    .appendingPathComponent(sourceID, isDirectory: true)
            )
        }
        await manager.ensureOfflineAudioSnapshot(for: songs[0])

        let first = Task { @MainActor in
            await manager.downloadSourceForOffline(sourceID: sourceID, songs: songs)
        }
        var started = 0
        let deadline = Date().addingTimeInterval(5)
        while started == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            started = await connector.connectAttempts
        }
        guard started > 0 else {
            first.cancel()
            _ = await first.value
            throw XCTSkip("离线下载在本环境没有走到 connector, 无法验证替换语义")
        }
        XCTAssertTrue(manager.activeOfflineSourceCacheSourceIDs.contains(sourceID))

        // 第二轮登记后会取消并等待第一轮退出, 所以 first 只可能因为被替换而返回。
        let second = Task { @MainActor in
            await manager.downloadSourceForOffline(sourceID: sourceID, songs: songs)
        }
        let firstResult = await first.value
        XCTAssertEqual(firstResult.completedCount, 0)
        let cancelledAfterReplacement = await connector.cancelledCount
        XCTAssertGreaterThan(cancelledAfterReplacement, 0)
        // 旧 run 的收尾不能把新 run 的「正在缓存」状态一起抹掉。
        XCTAssertTrue(manager.activeOfflineSourceCacheSourceIDs.contains(sourceID))

        // 登记表里现在是新那一轮, 停用源必须能取消到它。
        manager.sourceAvailabilityDidChange(sourceID: sourceID, isEnabled: false)
        _ = await second.value
        XCTAssertFalse(manager.activeOfflineSourceCacheSourceIDs.contains(sourceID))
    }

    private static func boundedDownloadTemporaryFiles() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: FileManager.default.temporaryDirectory.path
        )) ?? []
        return Set(names.filter { $0.hasPrefix("Primuse-HTTPS-") })
    }
}

/// 下载会一直挂着直到被取消的假 connector。
private actor SuspendingOfflineConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private(set) var connectAttempts = 0
    private(set) var cancelledCount = 0

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {
        connectAttempts += 1
        do {
            try await Task.sleep(for: .seconds(20))
        } catch {
            cancelledCount += 1
            throw error
        }
        throw SourceError.timeout
    }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        throw URLError(.unsupportedURL)
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// 记录「每批删除前复核保护集」这个回调被调了几次, 顺便让第一批之后的
/// 复核把剩下的文件全部标成受保护。
private actor AudioCacheProtectionRefreshProbe {
    private(set) var count = 0

    func record() -> Int {
        count += 1
        return count
    }
}

private actor StreamingDownloadCancellationProbe {
    private(set) var wasCancelled = false

    func markCancelled() {
        wasCancelled = true
    }
}

private final class OfflineBoundedDownloadURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responseBody = Data()

    static func configure(body: Data) {
        lock.withLock { responseBody = body }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.lock.withLock { Self.responseBody }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(body.count)"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class LibrarySearchNavigationTests: XCTestCase {
    func testLeavingParentDoesNotClearTheNewFolder() {
        let navigation = LibrarySearchNavigation()
        let parent = UUID()
        let child = UUID()
        let childScope = LibrarySearchScope(title: "Disc", songIDs: ["disc-song"], includesSubfolders: true)
        navigation.register(owner: parent, tab: 1) {
            LibrarySearchScope(title: "Album", songIDs: ["disc-song", "album-song"])
        }
        navigation.register(owner: child, tab: 1) { childScope }
        navigation.remove(owner: parent)
        XCTAssertEqual(navigation.scope(for: 1), childScope)
        navigation.remove(owner: child)
        XCTAssertNil(navigation.scope(for: 1))
    }

    func testScopeIsResolvedWhenSearchOpensAndIsolatedByTab() {
        let navigation = LibrarySearchNavigation()
        var songs: Set<String> = ["first"]
        let owner = UUID()
        navigation.register(owner: owner, tab: 1) {
            LibrarySearchScope(title: "Playlist", songIDs: songs)
        }
        songs.insert("new")
        let captured = navigation.scope(for: 1)
        navigation.remove(owner: owner)
        XCTAssertEqual(captured?.songIDs, ["first", "new"])
        XCTAssertNil(navigation.scope(for: 0))
        XCTAssertNil(navigation.scope(for: 1))
        XCTAssertNil(navigation.scope(for: 3))
    }

    func testDirectoryOverviewKeepsGlobalSearch() {
        let navigation = LibrarySearchNavigation()
        navigation.register(owner: UUID(), tab: 1) { nil }
        XCTAssertNil(navigation.scope(for: 1))
    }

    func testHomeAndSettingsNeverCaptureScopesEvenWithLibraryDetailPages() {
        let navigation = LibrarySearchNavigation()
        for tab in [0, 1, 2, 3] {
            navigation.register(owner: UUID(), tab: tab) {
                LibrarySearchScope(title: "Album", songIDs: ["song"], kind: .album)
            }
        }
        XCTAssertNotNil(navigation.scope(for: 1))
        for tab in [0, 2, 3] {
            XCTAssertNil(navigation.scope(for: tab))
        }
    }

    func testReturningToLibraryRootClearsThePreviousDetailScope() {
        let navigation = LibrarySearchNavigation()
        let detail = UUID()
        navigation.register(owner: detail, tab: 1) {
            LibrarySearchScope(title: "Playlist", songIDs: ["song"])
        }
        navigation.remove(owner: detail)
        XCTAssertNil(navigation.scope(for: 1))
    }

    func testReturningToParentRestoresItsScope() {
        let navigation = LibrarySearchNavigation()
        let parent = UUID()
        let child = UUID()
        navigation.register(owner: parent, tab: 1) { LibrarySearchScope(title: "Parent", songIDs: ["a", "b"]) }
        navigation.register(owner: child, tab: 1) { LibrarySearchScope(title: "Child", songIDs: ["b"]) }
        navigation.remove(owner: child)
        XCTAssertEqual(navigation.scope(for: 1)?.songIDs, ["a", "b"])
    }
}

/// 主 actor 心跳: 只要主 actor 还能被调度, `ticks` 就会增长。用来证明某段
/// 阻塞工作确实没有占着主 actor —— 比在异步上下文里看线程身份更贴近契约。
@MainActor
private final class MainActorHeartbeat {
    private(set) var ticks = 0
    private var isStopped = false

    func run() async {
        // 上限只是防止调用方忘记 stop 时空转, 正常路径由 `stop()` 结束。
        while !isStopped, ticks < 1_000_000 {
            ticks += 1
            await Task.yield()
        }
    }

    func stop() { isStopped = true }
}

@MainActor
final class ListeningHistoryClassificationTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var spoken: SpokenWordStore!
    private var history: PlayHistoryStore!
    private let now = Date()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: directory.lastPathComponent)!
        spoken = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        history = makeHistory()
    }

    override func tearDownWithError() throws {
        history.flush()
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        try FileManager.default.removeItem(at: directory)
    }

    private func makeHistory() -> PlayHistoryStore {
        PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"), defaults: defaults, spokenWordStore: spoken)
    }

    private func song(_ id: String, genre: String? = nil, path: String? = nil, source: String = "nas") -> Song {
        Song(id: id, title: "Title \(id)", albumTitle: "Album \(id)", artistName: "Artist \(id)", duration: 4_800,
             fileFormat: .mp3, filePath: path ?? "/media/\(id).mp3", sourceID: source, genre: genre)
    }

    private func entry(_ song: Song, offset: TimeInterval = 60) -> PlayHistoryStore.Entry {
        .init(songID: song.id, songTitle: song.title, artistName: song.artistName ?? "", albumTitle: song.albumTitle ?? "",
              playedAt: now.addingTimeInterval(-offset), listenedSec: 120, sourceID: song.sourceID)
    }

    private func library(_ songs: [Song]) async throws -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library-\(UUID().uuidString)"))
        library.addSongs(songs)
        for _ in 0..<300 where library.visibleSongs.count != songs.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        XCTAssertEqual(library.visibleSongs.count, songs.count)
        return library
    }

    func testRecordedTypesSurviveRestartAndFilterEveryMusicSurface() throws {
        let songs = [song("music"), song("book", path: "/Books/book.m4b"), song("local-podcast", genre: "Podcast"),
                     song("podcast:episode"), song("legacy-podcast", source: PodcastPlaybackSong.sourceID),
                     song("radio:station"), song("legacy-radio", source: RadioStation.playbackSourceID)]
        for song in songs { history.record(song: song, startedAt: now.addingTimeInterval(-60), listenedSec: 120) }
        history.flush()
        let restored = makeHistory()
        XCTAssertEqual(restored.entries.count, songs.count)
        XCTAssertEqual(restored.musicEntries.map(\.songID), ["music"], "Long music must stay music")
        let context = restored.classification
        for range in PlayHistoryStore.Range.allCases {
            let snapshot = ListeningStatsChartsView.makeStatsSnapshot(entries: restored.entries, classification: context,
                range: range, displayYear: nil, now: now, calendar: ListeningCalendar.current)
            XCTAssertEqual(snapshot.summary.totalPlays, 1)
            XCTAssertEqual(snapshot.summary.totalSec, 120)
            XCTAssertEqual(snapshot.spokenWordSec, 120, "Podcasts must not count as audiobook time")
            XCTAssertEqual(snapshot.topSongs.map(\.title), ["Title music"])
            XCTAssertEqual(snapshot.topArtists.map(\.title), ["Artist music"])
            XCTAssertEqual(snapshot.topAlbums.map(\.title), ["Album music"])
        }
        let music = restored.musicEntries
        for period in HomeListeningPeriod.allCases {
            for category in [HomeListeningCategory.songs, .artists, .albums] {
                let ranks = HomeListeningRanking.ranks(events: music.map(\.listeningEvent), songs: [:], folders: nil,
                    period: period, category: category, now: now)
                XCTAssertEqual(ranks.count, 1)
                XCTAssertEqual(ranks.first?.songIDs, ["music"])
            }
        }
        let year = ListeningCalendar.current.component(.year, from: now)
        let report = try XCTUnwrap(YearlyReportAnalyzer.compute(year: year, music: music, traits: [:], now: now, calendar: ListeningCalendar.current))
        XCTAssertEqual(report.songs.map(\.title), ["Title music"])
        XCTAssertEqual(report.sources.reduce(0) { $0 + $1.plays }, 1)
    }

    func testLegacyEntriesStayExcludedWhenSourceIsDisabledRemovedAndRestarted() async throws {
        let music = song("music", source: "music-source")
        let book = song("book", genre: "Audiobook")
        let podcast = song("podcast-file", genre: "Podcast")
        let library = try await library([music, book, podcast])
        history.mergeRemoteEntries([entry(music), entry(book), entry(podcast)])
        history.refreshClassification(library: library)
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
        library.updateDisabledSourceIDs(["nas"])
        history.refreshClassification(library: library)
        XCTAssertTrue(library.spokenWordSongIDs.isEmpty)
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
        await library.removeSongsForSource("nas")
        history.refreshClassification(library: library)
        history.flush()
        XCTAssertEqual(makeHistory().musicEntries.map(\.songID), [music.id])
    }

    func testLegacyIdentityRecoveryDoesNotGuessFromTitleAlone() async throws {
        let book = song("new-book", genre: "Audiobook")
        var old = entry(book)
        old = .init(songID: "old-book", songTitle: old.songTitle, artistName: old.artistName, albumTitle: old.albumTitle,
                    playedAt: old.playedAt, listenedSec: old.listenedSec, sourceID: "old-source")
        let library = try await library([book])
        history.mergeRemoteEntries([old])
        history.refreshClassification(library: library)
        await history.waitForClassificationRecovery()
        XCTAssertTrue(history.musicEntries.isEmpty)
        XCTAssertEqual(history.entries.first?.content?.kind, .spokenWord)
        var music = book
        music.id = "same-name-music"
        music.genre = "Rock"
        let ambiguousLibrary = try await self.library([book, music])
        let context = PlayHistoryStore.Classification(library: ambiguousLibrary.authoritativeCatalogLookup ?? ambiguousLibrary.lookupOutsideTheModel).recoveringLegacyEntries([old])
        XCTAssertNil(context.recoveredContent[old.songID])
        var incomplete = old
        incomplete = .init(songID: "unrelated", songTitle: book.title, artistName: "", albumTitle: "",
                            playedAt: old.playedAt, listenedSec: 120, sourceID: "nas")
        XCTAssertNil(context.recoveringLegacyEntries([incomplete]).recoveredContent[incomplete.songID])
    }

    func testLegacyRecoveryDoesNotRestoreClearedHistoryOrOverwriteNewPlays() async throws {
        let book = song("new-book", genre: "Audiobook")
        let old = PlayHistoryStore.Entry(songID: "old-book", songTitle: book.title,
            artistName: book.artistName ?? "", albumTitle: book.albumTitle ?? "",
            playedAt: now, listenedSec: 120, sourceID: "old-source")
        let library = try await library([book])
        history.mergeRemoteEntries([old])
        history.refreshClassification(library: library)
        history.clearAll()
        let music = song("new-play", source: "music")
        history.record(song: music, startedAt: now.addingTimeInterval(1), listenedSec: 120)
        await history.waitForClassificationRecovery()
        XCTAssertEqual(history.entries.map(\.songID), [music.id])
        XCTAssertEqual(history.musicEntries.map(\.songID), [music.id])
    }

    func testManualCorrectionsUpdateOldHistoryAndCanReturnItToMusic() {
        let item = song("manual")
        history.mergeRemoteEntries([entry(item)])
        var previous = history.snapshotRevision
        for kind: ListeningContentKind in [.spokenWord, .music, .podcast, .music] {
            spoken.setKind(kind, forSongIDs: [item.id])
            history.refreshClassification()
            XCTAssertNotEqual(history.snapshotRevision, previous)
            XCTAssertEqual(history.musicEntries.count, kind == .music ? 1 : 0)
            previous = history.snapshotRevision
        }
    }

    func testRemoteLegacyCopyCannotEraseClassificationAndTypedCorrectionNotifiesReaders() {
        let book = song("book", genre: "Audiobook")
        history.record(song: book, startedAt: now.addingTimeInterval(-60), listenedSec: 120)
        history.mergeRemoteEntries([entry(book)])
        XCTAssertEqual(history.entries.first?.content?.kind, .spokenWord)
        XCTAssertTrue(history.musicEntries.isEmpty)
        let changed = expectation(description: "Remote correction refreshes readers without a sync echo")
        let token = NotificationCenter.default.addObserver(forName: .primuseListeningStatsDidChange, object: history, queue: nil) { note in
            if note.userInfo?["origin"] as? String == "remote" { changed.fulfill() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        var correction = entry(book)
        correction.content = .init(kind: .music)
        history.mergeRemoteEntries([correction])
        XCTAssertEqual(history.musicEntries.count, 1)
        wait(for: [changed], timeout: 1)
    }

    func testArchiveMergeAndIDRemapPreserveContentEvidence() throws {
        let book = song("book", genre: "Audiobook")
        var classified = entry(book)
        classified.content = .init(kind: .spokenWord)
        let legacy = entry(book)
        for merged in [PlayHistoryArchiver.merged(live: [legacy], archived: [classified], clearedAt: nil),
                       PlayHistoryArchiver.merged(live: [classified], archived: [legacy], clearedAt: nil)] {
            XCTAssertEqual(merged.count, 1)
            XCTAssertTrue(PlayHistoryStore.musicEntries(merged).isEmpty)
        }
        history.mergeRemoteEntries([classified])
        history.remapSongIDs([book.id: "remapped"])
        XCTAssertEqual(history.entries.first?.songID, "remapped")
        XCTAssertTrue(makeHistory().musicEntries.isEmpty)
        let oldPayload = try JSONEncoder().encode([legacy])
        XCTAssertNil(try JSONDecoder().decode([PlayHistoryStore.Entry].self, from: oldPayload).first?.content)
    }

    func testLegacyProgressFolderAndServerLibraryEvidenceExcludeNonMusic() {
        let item = song("legacy-progress")
        var context = PlayHistoryStore.Classification(legacySpokenWordIDs: [item.id])
        XCTAssertEqual(context.space(for: entry(item)), .spokenWord)
        context.inputs.overrides[item.id] = .music
        XCTAssertEqual(context.space(for: entry(item)), .music)

        let sources = [MusicSource(id: "nas", name: "NAS", type: .webdav),
                       MusicSource(id: "server", name: "Server", type: .jellyfin)]
        let rules = SpokenWordFolderRules(folderTags: [
            "nas": ["/Podcasts": .podcast], "server": ["/libraries/books": .spokenWord]
        ], sources: sources.map { LibraryFolderSourceDescriptor(source: $0) })
        context = .init(inputs: .init(folderRules: rules))
        var local = entry(song("untagged", path: "/Podcasts/show/01.mp3"))
        local.content = .init(kind: .music, filePath: "/Podcasts/show/01.mp3")
        XCTAssertEqual(context.space(for: local), .podcast)
        let payload = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .aggregate, tracks: [
            .init(remoteTrackID: "1", title: "Chapter", playCount: 20,
                  content: .init(songID: "hashed", filePath: "/items/1.mp3", serverLibraryID: "books"))
        ])
        XCTAssertTrue(ServerListeningStatsService.musicPayload(payload, sourceID: "server", classification: context).tracks.isEmpty)
        context.inputs.overrides["hashed"] = .music
        XCTAssertEqual(ServerListeningStatsService.musicPayload(payload, sourceID: "server", classification: context).tracks.count, 1)
    }

    func testArchiveOnlyLegacyRecordsAreEnrichedWithoutChangingDatesOrCounts() async throws {
        let book = song("archived-book", genre: "Audiobook")
        let library = try await library([book])
        let archived = PlayHistoryArchiver.ArchivedYear(year: 2025, entries: [entry(book)], archivedAt: now)
        let url = directory.appendingPathComponent("year-2025.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(archived).write(to: url)
        let context = PlayHistoryStore.Classification(library: library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel)
        PlayHistoryArchiver.refreshClassification(in: directory, using: context)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(PlayHistoryArchiver.ArchivedYear.self, from: Data(contentsOf: url))
        XCTAssertEqual(restored.entries.count, 1)
        XCTAssertEqual(restored.archivedAt.timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(restored.entries[0].listenedSec, 120)
        XCTAssertTrue(PlayHistoryStore.musicEntries(restored.entries).isEmpty, "No library is needed after archive migration")
        XCTAssertTrue(PlayHistoryArchiver.merged(live: [], archived: restored.entries, clearedAt: now).isEmpty)
    }

    func testServerAggregateEventsAndCumulativeCountersUseTheSameClassification() async throws {
        let music = song("server-music", path: "/songs/music.mp3")
        let book = song("server-book", path: "/songs/book.m4b")
        let podcast = song("server-podcast", genre: "Podcast", path: "/songs/podcast.mp3")
        let library = try await library([music, book, podcast])
        var context = PlayHistoryStore.Classification(library: library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel)
        let items = [music, book, podcast]
        let counters = zip(["music", "book", "podcast"], items).map { remote, song in
            ServerListeningTrackAggregate(remoteTrackID: remote, title: song.title, playCount: 50,
                content: .init(songID: song.id, filePath: song.filePath, genre: song.genre))
        }
        let events = counters.map { ServerListeningEvent(id: $0.remoteTrackID, remoteTrackID: $0.remoteTrackID,
            title: $0.title, playedAt: now, content: $0.content) }
        let aggregate = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .aggregate, tracks: counters)
        let eventPayload = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .events,
            events: events, allTimePlayCount: 150, cumulativeTracks: counters)
        for includeLibrary in [true, false] {
            context.library = includeLibrary ? (library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel) : nil
            let filtered = ServerListeningStatsService.musicPayload(aggregate, sourceID: "nas", classification: context)
            XCTAssertEqual(filtered.tracks.map(\.remoteTrackID), ["music"])
            XCTAssertTrue(filtered.isStructurallyValid)
            let history = ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context)
            XCTAssertEqual(history.events.map(\.remoteTrackID), ["music"])
            XCTAssertEqual(history.allTimePlayCount, 50, "Do not subtract a short history from all-time totals")
            XCTAssertTrue(history.isStructurallyValid)
        }
        context.inputs.overrides[music.id] = .podcast
        XCTAssertTrue(ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context).events.isEmpty)
        context.inputs.overrides[music.id] = .music
        XCTAssertEqual(ServerListeningStatsService.musicPayload(eventPayload, sourceID: "nas", classification: context).events.count, 1)
        let legacy = ServerListeningStatsPayload(accountFingerprint: "account", temporalDetail: .events,
                                                events: events, allTimePlayCount: 150)
        XCTAssertNil(ServerListeningStatsService.musicPayload(legacy, sourceID: "nas", classification: context).allTimePlayCount)
        let roundTrip = try JSONDecoder().decode(ServerListeningStatsPayload.self, from: JSONEncoder().encode(eventPayload))
        XCTAssertEqual(roundTrip, eventPayload)
    }

    func testAnnualReportRefreshesAfterClassificationWithoutANewPlay() async throws {
        let item = song("annual-\(UUID().uuidString)")
        for index in 1...30 {
            history.record(song: item, startedAt: now.addingTimeInterval(-Double(index) * 60), listenedSec: 120)
        }
        let model = ListeningStatsView.Model()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let intelligence = MusicIntelligenceService(settingsStore: settings,
            lyricsTranscriptionSettingsStore: LyricsTranscriptionSettingsStore(
                defaults: defaults, legacySettingsStore: settings, syncsThroughICloud: false),
            recommendationReuseDefaults: defaults)
        let host = UIHostingController(rootView: ListeningStatsView(model: model, history: history)
            .environment(sources).environment(intelligence))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<200 where model.snapshot == nil { try await Task.sleep(for: .milliseconds(25)) }
        let before = try XCTUnwrap(model.snapshot?.playsThisYear)
        XCTAssertGreaterThanOrEqual(before, 30)
        spoken.setKind(.spokenWord, forSongIDs: [item.id])
        history.refreshClassification()
        for _ in 0..<200 where model.snapshot?.playsThisYear != before - 30 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.snapshot?.playsThisYear, before - 30)
        spoken.setKind(.music, forSongIDs: [item.id])
        history.refreshClassification()
        for _ in 0..<200 where model.snapshot?.playsThisYear != before { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.snapshot?.playsThisYear, before)
    }
}

#if os(iOS)
@MainActor
final class SongListAppearanceLayoutTests: XCTestCase {
    func testLibraryRowNumbersDefaultToVisibleAndRespondToPersistedChanges() async throws {
        let suite = "LibraryRowNumbers.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = UIHostingController(rootView:
            SongRowNumberedTitle(number: 12345, title: "A Song").defaultAppStorage(defaults))
        let constraint = CGSize(width: 1000, height: 100)
        let visible = host.sizeThatFits(in: constraint)
        XCTAssertNil(defaults.object(forKey: LibraryRowNumberPreferences.storageKey))
        defaults.set(false, forKey: LibraryRowNumberPreferences.storageKey)
        try await Task.sleep(for: .milliseconds(100))
        let hidden = host.sizeThatFits(in: constraint)
        XCTAssertGreaterThan(visible.width, hidden.width + 10)
        let relaunched = UIHostingController(rootView:
            SongRowNumberedTitle(number: 12345, title: "A Song").defaultAppStorage(defaults))
        XCTAssertEqual(relaunched.sizeThatFits(in: constraint).width, hidden.width, accuracy: 0.5)
        defaults.set(true, forKey: LibraryRowNumberPreferences.storageKey)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.sizeThatFits(in: constraint).width, visible.width, accuracy: 0.5)
    }

    func testAppearancesResolveStoredValuesAndMapTheShortLivedStyles() {
        XCTAssertEqual(SongListAppearance.allCases, [.list, .timeline, .artwork])
        XCTAssertEqual(SongListAppearance.resolved("list"), .list)
        XCTAssertEqual(SongListAppearance.resolved("timeline"), .timeline)
        XCTAssertEqual(SongListAppearance.resolved("artwork"), .artwork)
        // 中间几天的方块、聚焦换成最接近的封面、时间线，不退回列表。
        XCTAssertEqual(SongListAppearance.resolved("tiles"), .artwork)
        XCTAssertEqual(SongListAppearance.resolved("focus"), .timeline)
        for unknown in ["obsolete", "", "Timeline"] {
            XCTAssertEqual(SongListAppearance.resolved(unknown), .list)
        }
        XCTAssertNil(SongListAppearance.list.timelineStyle)
        XCTAssertEqual(SongListAppearance.timeline.timelineStyle, .timeline)
        XCTAssertEqual(SongListAppearance.artwork.timelineStyle, .artwork)
        XCTAssertEqual(SongListAppearance.storageKey, "songListAppearance")
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(SongListAppearance.storageKey))
    }

    func testTimelineAndArtworkRowsKeepTheirSlotAcrossStatesSidesAndDirections() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        let manager = SourceManager(sourcesProvider: { [] }, songsProvider: { [] })
        defer { try? FileManager.default.removeItem(at: directory) }
        await library.whenReady()
        let song = Song(id: "timeline-layout", title: "A Time of Quiet Between the Storms", albumTitle: "Interstellar",
                        artistName: "Hans Zimmer", duration: 180, fileFormat: .flac, filePath: "",
                        sourceID: "timeline-layout")
        func host(_ view: some View, width: CGFloat, typeSize: DynamicTypeSize,
                  direction: LayoutDirection = .leftToRight, emphasis: Double = 0) -> UIHostingController<AnyView> {
            UIHostingController(rootView: AnyView(view
                .environment(library).environment(manager)
                .environment(\.songTimelineWidth, width)
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.layoutDirection, direction)
                .environment(\.songLocationEmphasis, emphasis)))
        }
        func row(_ style: SongTimelineGeometry.Style, ordinal: Int, busy: Bool = false,
                 isSelected: Bool? = nil) -> AnyView {
            switch style {
            case .timeline:
                AnyView(SongTimelineRowContent(
                    song: song, title: song.title, artist: song.artistName, ordinal: ordinal,
                    isPlaying: busy, isLoading: busy, isUnavailable: busy, isReadingDetails: busy,
                    isSelected: isSelected))
            case .artwork:
                AnyView(SongArtworkRowContent(
                    song: song, title: song.title, artist: song.artistName, ordinal: ordinal,
                    isPlaying: busy, isLoading: busy, isUnavailable: busy, isReadingDetails: busy,
                    isSelected: isSelected))
            }
        }
        for style in [SongTimelineGeometry.Style.timeline, .artwork] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                for width in [320.0, 361, 393, 1024] as [CGFloat] {
                    let constraint = CGSize(width: width, height: 2000)
                    let plain = host(row(style, ordinal: 3991), width: width, typeSize: typeSize)
                        .sizeThatFits(in: constraint)
                    XCTAssertEqual(plain.width, width, accuracy: 0.5, "\(style) fills the stack width")
                    XCTAssertGreaterThan(plain.height, 40)
                    if typeSize == .large {
                        let base = style == .timeline
                            ? SongTimelineRowMetrics.timelineCardHeight
                            : SongTimelineRowMetrics.artworkCapsuleHeight
                        let geometry = SongTimelineGeometry(style: style, containerWidth: width, ordinal: 3991,
                                                            cardHeight: base, accessibilitySize: false,
                                                            rightToLeft: false)
                        XCTAssertEqual(plain.height, geometry.rowHeight, accuracy: 0.5,
                                       "The slot height is the geometry's, whatever overflows it")
                    }
                    let variants: [(String, UIHostingController<AnyView>)] = [
                        ("other side", host(row(style, ordinal: 3992), width: width, typeSize: typeSize)),
                        ("busy", host(row(style, ordinal: 3991, busy: true), width: width, typeSize: typeSize,
                                      emphasis: 1)),
                        ("selecting", host(row(style, ordinal: 3991, isSelected: true), width: width,
                                           typeSize: typeSize)),
                        ("right to left", host(row(style, ordinal: 3991), width: width, typeSize: typeSize,
                                               direction: .rightToLeft)),
                    ]
                    for (name, variant) in variants {
                        XCTAssertEqual(variant.sizeThatFits(in: constraint).height, plain.height, accuracy: 0.5,
                                       "\(style) \(name) at \(width) keeps the slot height")
                    }
                }
            }
        }
    }
}
#endif


@MainActor
final class LibraryStartupNavigationTests: XCTestCase {
    func testNavigationHintRequiresCompletedPublicationAndExactEnabledSources() {
        let name = "LibraryStartupNavigationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let sources: Set<String> = ["nas", "cloud"]
        LibraryStartupNavigationHint.record(isReady: false, hasSpokenWord: true,
                                            enabledSourceIDs: sources, defaults: defaults)
        XCTAssertFalse(LibraryStartupNavigationHint.showsSpokenWord(isReady: false, hasSpokenWord: false,
            enabledSourceIDs: sources, defaults: defaults))
        LibraryStartupNavigationHint.record(isReady: true, hasSpokenWord: true,
                                            enabledSourceIDs: sources, defaults: defaults)
        XCTAssertTrue(LibraryStartupNavigationHint.showsSpokenWord(isReady: false, hasSpokenWord: false,
            enabledSourceIDs: ["cloud", "nas"], defaults: defaults))
        XCTAssertFalse(LibraryStartupNavigationHint.showsSpokenWord(isReady: false, hasSpokenWord: false,
            enabledSourceIDs: ["nas"], defaults: defaults))
        XCTAssertFalse(LibraryStartupNavigationHint.showsSpokenWord(isReady: false, hasSpokenWord: false,
            enabledSourceIDs: ["nas", "replacement"], defaults: defaults))
        XCTAssertFalse(LibraryStartupNavigationHint.showsSpokenWord(isReady: true, hasSpokenWord: false,
            enabledSourceIDs: sources, defaults: defaults))
        LibraryStartupNavigationHint.record(isReady: true, hasSpokenWord: false,
                                            enabledSourceIDs: sources, defaults: defaults)
        XCTAssertFalse(LibraryStartupNavigationHint.showsSpokenWord(isReady: false, hasSpokenWord: true,
            enabledSourceIDs: sources, defaults: defaults))
    }

    func testStartupPlaybackWaitsAndConsumesOnlyLatestRequestOnce() async {
        let coordinator = LibraryStartupPlaybackCoordinator()
        coordinator.setContext(isVisible: true, isActive: true)
        let gate = ReadinessGate()
        let intent = LibraryStartupPlaybackIntent(commandGeneration: 0, queueRequest: 0, playID: nil)
        var plays: [Bool] = []
        for shuffled in [false, true] {
            coordinator.request(shuffled: shuffled, intent: intent, sourceIDs: ["nas"],
                prepare: { await gate.wait() ? shuffled : nil }, currentIntent: { intent }, currentSourceIDs: { ["nas"] }) { shuffled in
                    plays.append(shuffled)
                }
        }
        XCTAssertNotNil(coordinator.pending)
        XCTAssertTrue(plays.isEmpty)
        gate.release()
        await drain()
        XCTAssertNil(coordinator.pending)
        XCTAssertEqual(plays, [true])
        gate.release()
        await drain()
        XCTAssertEqual(plays, [true])
    }

    func testLeavingPageBackgroundingOrExplicitCancelNeverStartsPendingPlayback() async {
        for cancellation in 0..<3 {
            let coordinator = LibraryStartupPlaybackCoordinator()
            coordinator.setContext(isVisible: true, isActive: true)
            let gate = ReadinessGate()
            let intent = LibraryStartupPlaybackIntent(commandGeneration: 0, queueRequest: 0, playID: nil)
            var plays = 0
            coordinator.request(shuffled: false, intent: intent, sourceIDs: ["nas"],
                prepare: { await gate.wait() ? true : nil }, currentIntent: { intent }, currentSourceIDs: { ["nas"] }) { _ in
                    plays += 1
                }
            await drain()
            switch cancellation {
            case 0: coordinator.setContext(isVisible: false, isActive: true)
            case 1: coordinator.setContext(isVisible: true, isActive: false)
            default: coordinator.cancel()
            }
            coordinator.setContext(isVisible: true, isActive: true)
            gate.release()
            await drain()
            XCTAssertNil(coordinator.pending)
            XCTAssertEqual(plays, 0)
        }
    }

    func testNewTransportIntentQueueOrSourceChangeInvalidatesWaitingPlay() async {
        for change in 0..<4 {
            let coordinator = LibraryStartupPlaybackCoordinator()
            coordinator.setContext(isVisible: true, isActive: true)
            let gate = ReadinessGate()
            var intent = LibraryStartupPlaybackIntent(commandGeneration: 7, queueRequest: 3, playID: nil)
            var sources: Set<String> = ["nas"]
            var plays = 0
            coordinator.request(shuffled: false, intent: intent, sourceIDs: sources,
                prepare: { await gate.wait() ? true : nil }, currentIntent: { intent }, currentSourceIDs: { sources }) { _ in
                    plays += 1
                }
            await drain()
            switch change {
            case 0: intent = .init(commandGeneration: 8, queueRequest: 3, playID: nil)
            case 1: intent = .init(commandGeneration: 7, queueRequest: 4, playID: nil)
            case 2: intent = .init(commandGeneration: 7, queueRequest: 3, playID: UUID())
            default: sources = ["cloud"]
            }
            gate.release()
            await drain()
            XCTAssertNil(coordinator.pending)
            XCTAssertEqual(plays, 0)
        }
    }

    func testReadinessFailureDoesNotStartPlayback() async {
        let coordinator = LibraryStartupPlaybackCoordinator()
        coordinator.setContext(isVisible: true, isActive: true)
        let intent = LibraryStartupPlaybackIntent(commandGeneration: 0, queueRequest: 0, playID: nil)
        var plays = 0
        coordinator.request(shuffled: false, intent: intent, sourceIDs: ["nas"], prepare: { nil as Bool? },
            currentIntent: { intent }, currentSourceIDs: { ["nas"] }) { _ in plays += 1 }
        await drain()
        XCTAssertNil(coordinator.pending)
        XCTAssertEqual(plays, 0)
    }

    private func drain() async {
        for _ in 0..<12 { await Task.yield() }
    }

    @MainActor
    private final class ReadinessGate {
        var isReady = false
        var waiters: [CheckedContinuation<Bool, Never>] = []

        func wait() async -> Bool {
            if isReady { return true }
            return await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            isReady = true
            let pending = waiters
            waiters = []
            pending.forEach { $0.resume(returning: true) }
        }
    }
}
