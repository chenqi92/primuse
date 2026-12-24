#if os(iOS)
@preconcurrency import CarPlay
#endif
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:CarPlay 编辑器「添加内容」的歌曲候选,整份标题顺序按目录修订号记住 —— 目录没变时第二次(换查找词、重开)不再整列重排,
/// 给的就是同一份;目录一改(加歌、停用源)就重排,与当场排的相同。候选行(带查找、不带查找)与不记的时候逐行相同。
@MainActor
final class CarPlayPickerSongOrderTests: XCTestCase {
    #if os(iOS)
    func testTheSongOrderIsRememberedPerCatalogRevision() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayPickerSongOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        let titles = ["Zebra", "apple", "Apple", "Track 10", "Track 2", "ｔｒａｃｋ 2", "雨", "", "Blue"]
        let songs = titles.enumerated().map { offset, title in
            Song(id: "order-\(offset)", title: title, fileFormat: .flac, filePath: "/Music/\(offset).flac",
                 sourceID: offset.isMultiple(of: 3) ? "b" : "a")
        }
        _ = try catalog.apply(upserts: songs)

        let order = CarPlayPickerSongOrder()
        let first = try order.songKeys(in: catalog)
        XCTAssertEqual(first, try catalog.songKeysByTitle(), "the same order the picker sorts without the memo")
        XCTAssertEqual(try order.songKeys(in: catalog), first)
        XCTAssertEqual(order.sorts, 1, "the catalog did not change: no second sort")

        for query in ["", "track", "APPLE", "zz-none"] {
            let remembered = try CarPlayPickerCatalogQuery(kind: .song, query: query, songOrder: order).fetchRows(catalog)
            let sorted = try CarPlayPickerCatalogQuery(kind: .song, query: query).fetchRows(catalog)
            XCTAssertEqual(remembered.ids, sorted.ids, "rows for '\(query)'")
            XCTAssertEqual(remembered.revision, sorted.revision)
        }
        XCTAssertEqual(order.sorts, 1, "finding re-reads titles, not the whole order")

        _ = try catalog.apply(upserts: [Song(id: "order-new", title: "Aardvark", fileFormat: .flac,
                                             filePath: "/Music/new.flac", sourceID: "a")])
        let afterAdd = try order.songKeys(in: catalog)
        XCTAssertEqual(afterAdd, try catalog.songKeysByTitle())
        XCTAssertEqual(afterAdd.count, first.count + 1)
        XCTAssertEqual(order.sorts, 2, "a changed catalog sorts again")

        try catalog.setSourceEnabled(false, sourceID: "b")
        let afterDisable = try order.songKeys(in: catalog)
        XCTAssertEqual(afterDisable, try catalog.songKeysByTitle(), "a disabled source drops out")
        XCTAssertLessThan(afterDisable.count, afterAdd.count)
        XCTAssertEqual(order.sorts, 3)
    }

    func testSectionedByIndexLetterEnforcesLimitsAndOrdersDisplayIndexFromA() {
        let numeric = (0..<80).map { "00\($0) Track" }
        let letters = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"]
        let input = numeric + letters
        var seenIndices: [(String, Int)] = []
        let sections = CarPlaySceneDelegate.sectionedByIndexLetter(
            input,
            titleKey: { $0 },
            maxItems: 10,
            maxSections: 4
        ) { title, displayIndex in
            seenIndices.append((title, displayIndex))
            return CPListItem(text: title, detailText: nil)
        }
        XCTAssertLessThanOrEqual(sections.count, 4)
        XCTAssertEqual(sections.reduce(0) { $0 + $1.items.count }, 10)
        XCTAssertEqual(sections.first?.header, "A")
        XCTAssertEqual(seenIndices.first?.0, "Alpha")
        XCTAssertEqual(seenIndices.first?.1, 0)
        XCTAssertTrue(CarPlayArtworkLoadPolicy.shouldLoad(index: seenIndices[0].1))
        XCTAssertEqual(sections.last?.header, "D–#")

        let singleSection = CarPlaySceneDelegate.sectionedByIndexLetter(
            letters,
            titleKey: { $0 },
            maxItems: 3,
            maxSections: 1
        ) { title, _ in CPListItem(text: title, detailText: nil) }
        XCTAssertEqual(singleSection.count, 1)
        XCTAssertEqual(singleSection.first?.items.count, 3)
    }

    func testPlaylistArtworkSubscriptionSkipsDisabledSourcesAndRefreshesCover() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayPlaylistArtworkSub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        CarPlayPlaylistArtworkMemberCache.removeAll()
        let library = MusicLibrary(
            disabledSourceIDs: ["src-disabled"],
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let disabledSongs = (0..<15).map { idx in
            Song(
                id: "dis-\(idx)",
                title: "Disabled \(idx)",
                albumTitle: "Hidden Album",
                artistName: "Hidden Artist",
                duration: 180,
                fileFormat: .mp3,
                filePath: "/disabled/\(idx).mp3",
                sourceID: "src-disabled"
            )
        }
        let visibleSongs = (0..<3).map { idx in
            Song(
                id: "vis-\(idx)",
                title: "Visible \(idx)",
                albumTitle: "Visible Album",
                artistName: "Visible Artist",
                duration: 200,
                fileFormat: .flac,
                filePath: "/visible/\(idx).flac",
                sourceID: "src-enabled"
            )
        }
        library.addSongs(disabledSongs + visibleSongs, affectedSourceIDs: ["src-disabled", "src-enabled"])
        let playlist = library.createPlaylist(
            name: "Mixed Sources",
            songIDs: disabledSongs.map(\.id) + visibleSongs.map(\.id)
        )
        await library.waitForCatalogMirror()

        // Synchronous path stays off SQLite on cold cache instead of returning raw disabled IDs.
        let coldSync = CarPlayHomeContent.artworkSongIDs(.playlist(playlist), library: library)
        XCTAssertTrue(coldSync.isEmpty)

        // Off-main resolution skips the 15 disabled-source tracks and captures the visible members.
        let resolved = await CarPlayHomeContent.resolveArtworkSongIDs(.playlist(playlist), library: library)
        XCTAssertEqual(resolved, Set(["vis-0", "vis-1", "vis-2"]))
        XCTAssertEqual(CarPlayHomeContent.artworkSongIDs(.playlist(playlist), library: library), resolved)

        // Caching artwork for a visible member after the disabled prefix triggers playlist cover refresh.
        let center = NotificationCenter()
        let updates = CarPlayArtworkUpdates(center: center)
        let owner = NSObject()
        var refreshCount = 0
        updates.bind(owner: owner, songIDs: resolved) {
            refreshCount += 1
        }
        center.post(name: .primuseArtworkDidCache, object: "dis-0")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(refreshCount, 0)

        center.post(name: .primuseArtworkDidCache, object: "vis-1")
        let deadline = ContinuousClock.now + .seconds(1)
        while refreshCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(refreshCount, 1)
        await library.stopCatalogMirror()
    }

    func testNowPlayingNavigationCacheResolvesOffMainAndInvalidatesOnSourceDisable() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayNowPlayingNav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let song = Song(
            id: "nav-song-1",
            title: "Night Drive",
            albumTitle: "Midnight",
            artistName: "Synth Band",
            duration: 220,
            fileFormat: .flac,
            filePath: "/music/night-drive.flac",
            sourceID: "src-nav"
        )
        library.addSongs([song], affectedSourceIDs: ["src-nav"])
        await library.waitForCatalogMirror()
        // 专辑、艺人的 id 是入库时派生的:车机拿到的总是曲库里存着的那一行,不是这里手写的这个值。
        let stored = try XCTUnwrap(library.song(id: song.id))

        let cache = CarPlayNowPlayingNavigationCache()
        var resolvedCallbacks = 0
        let initial = cache.availability(for: stored, in: library) {
            resolvedCallbacks += 1
        }
        XCTAssertEqual(initial, .empty, "Cold lookup returns synchronously without blocking on SQLite")

        let deadline = ContinuousClock.now + .seconds(2)
        while resolvedCallbacks == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(resolvedCallbacks, 1)
        let warm = cache.availability(for: stored, in: library) { resolvedCallbacks += 1 }
        XCTAssertTrue(warm.hasAlbum)
        XCTAssertTrue(warm.hasArtist)
        XCTAssertTrue(warm.hasLinkedArtists)
        XCTAssertEqual(resolvedCallbacks, 1, "Warm hit must not schedule another resolution")

        library.updateDisabledSourceIDs(["src-nav"])
        await library.waitForCatalogMirror()
        _ = cache.availability(for: stored, in: library) { resolvedCallbacks += 1 }
        let disableDeadline = ContinuousClock.now + .seconds(2)
        while resolvedCallbacks < 2, ContinuousClock.now < disableDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterDisable = cache.availability(for: stored, in: library) { resolvedCallbacks += 1 }
        XCTAssertFalse(afterDisable.hasAlbum)
        XCTAssertFalse(afterDisable.hasArtist)
        XCTAssertFalse(afterDisable.hasLinkedArtists)
        await library.stopCatalogMirror()
    }

    /// 「前往专辑 / 艺人」点下去推的页，和按钮亮不亮读同一处：目录暂停跟写时内存那条只答 nil，这里照样找得到。
    func testNowPlayingNavigationTargetsFollowTheCatalogWhileWritesAreSuspended() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayNowPlayingTargets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(
            storageDirectory: directory, deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        let song = Song(
            id: "nav-target-1", title: "Night Drive", albumTitle: "Midnight", artistName: "Synth Band",
            duration: 220, fileFormat: .flac, filePath: "/music/night-drive.flac", sourceID: "src-nav"
        )
        library.addSongs([song], affectedSourceIDs: ["src-nav"])
        await library.waitForCatalogMirror()
        let stored = try XCTUnwrap(library.song(id: song.id))
        let albumID = try XCTUnwrap(stored.albumID)

        library.catalogHost?.pendingWrites.suspend()
        XCTAssertNil(library.visibleAlbum(id: albumID), "the in-memory lookup gives up while writes are suspended")
        let targets = await CarPlayNowPlayingNavigationCache.targets(for: stored, in: library)
        XCTAssertEqual(targets.album?.id, albumID)
        XCTAssertEqual(targets.artists.map(\.name), ["Synth Band"])
        let availability = await CarPlayNowPlayingNavigationCache.resolve(song: stored, in: library)
        XCTAssertTrue(availability.hasAlbum && availability.hasLinkedArtists)
        library.catalogHost?.pendingWrites.resumeFollowing()

        library.updateDisabledSourceIDs(["src-nav"])
        await library.waitForCatalogMirror()
        let disabled = await CarPlayNowPlayingNavigationCache.targets(for: stored, in: library)
        XCTAssertNil(disabled.album)
        XCTAssertTrue(disabled.artists.isEmpty)
        await library.stopCatalogMirror()
    }

    func testCarPlayNowPlayingButtonsExposeSelectedStateAndAccessibilityLabels() throws {
        let player = AppServices.shared.playerService
        let delegate = CarPlaySceneDelegate()
        let originalSong = player.currentSong
        let originalShuffle = player.shuffleEnabled
        let originalRepeat = player.repeatMode
        defer {
            player.currentSong = originalSong
            player.shuffleEnabled = originalShuffle
            player.repeatMode = originalRepeat
            delegate.refreshNowPlayingButtons()
        }
        player.currentSong = nil
        let emptyQuality = delegate.makeNowPlayingButton(.audioQuality)
        XCTAssertEqual(emptyQuality.accessibilityLabel, NSLocalizedString(CarPlayNowPlayingAction.audioQuality.titleKey, comment: ""))
        XCTAssertFalse(emptyQuality.isEnabled)

        player.currentSong = Song(id: "cp-a11y-song", title: "Highway", artistName: "Band",
                                  fileFormat: .flac, filePath: "/highway.flac", sourceID: "fixture")
        player.shuffleEnabled = true
        player.repeatMode = .one
        let shuffle = delegate.makeNowPlayingButton(.shuffle)
        XCTAssertTrue(shuffle.isSelected)
        XCTAssertTrue(shuffle.accessibilityLabel?.contains(String(localized: "a11y_value_on")) == true)
        let repeatButton = delegate.makeNowPlayingButton(.repeatMode)
        XCTAssertTrue(repeatButton.isSelected)
        XCTAssertEqual(repeatButton.accessibilityLabel, String(localized: "play_mode_repeat_one"))
        let skipBack = delegate.makeNowPlayingButton(.skipBackward)
        XCTAssertTrue(skipBack.accessibilityLabel?.contains("\(player.spokenWordSkipBackwardSeconds)") == true)

        let list = CPListTemplate(title: "Test", sections: [])
        var configuration = CarPlayLayoutConfiguration()
        configuration.blocks.append(.init(id: "siri-a11y", kind: .siri))
        delegate.configureNavigation(on: list, configuration: configuration, isTabRoot: false)
        XCTAssertEqual(list.trailingNavigationBarButtons.first?.accessibilityLabel, String(localized: "carplay_search_title"))
        if list.trailingNavigationBarButtons.count > 1 {
            XCTAssertEqual(list.trailingNavigationBarButtons[1].accessibilityLabel, "Siri")
        }
    }

    func testArtworkCacheKeyInvalidatesOnSourceDisablePlaylistReorderAndInPlaceRescrape() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayArtworkCacheKey-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        CarPlayRenderedArtwork.removeAll()
        let library = MusicLibrary(
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let songA = Song(
            id: "cp-key-a",
            title: "First",
            albumTitle: "Shared Album",
            artistName: "Band",
            fileFormat: .flac,
            filePath: "/a.flac",
            sourceID: "src-a"
        )
        let songB = Song(
            id: "cp-key-b",
            title: "Second",
            albumTitle: "Shared Album",
            artistName: "Band",
            fileFormat: .flac,
            filePath: "/b.flac",
            sourceID: "src-b"
        )
        library.addSongs([songA, songB], affectedSourceIDs: ["src-a", "src-b"])
        let playlist = library.createPlaylist(name: "Roadtrip", songIDs: [songA.id, songB.id])
        await library.waitForCatalogMirror()
        let album = try XCTUnwrap(library.visibleAlbum(id: library.song(id: songA.id)?.albumID ?? ""))

        let initialPlaylistKey = CarPlayHomeContent.artworkCacheKey(.playlist(playlist), pixelSize: 88, library: library)
        let initialAlbumKey = CarPlayHomeContent.artworkCacheKey(.album(album), pixelSize: 88, library: library)
        CarPlayRenderedArtwork.store(UIImage(), forKey: initialPlaylistKey)
        XCTAssertNotNil(CarPlayRenderedArtwork.image(forKey: initialPlaylistKey))

        // Reordering playlist members invalidates the rendered playlist cache key.
        library.reorderPlaylistSongs(playlistID: playlist.id, listedOrder: [songB.id, songA.id])
        let reorderedPlaylist = library.playlists.first(where: { $0.id == playlist.id }) ?? playlist
        let afterReorderKey = CarPlayHomeContent.artworkCacheKey(.playlist(reorderedPlaylist), pixelSize: 88, library: library)
        XCTAssertNotEqual(afterReorderKey, initialPlaylistKey)

        // Disabling a source invalidates both playlist and album keys.
        library.updateDisabledSourceIDs(["src-a"])
        await library.waitForCatalogMirror()
        let afterDisablePlaylistKey = CarPlayHomeContent.artworkCacheKey(.playlist(reorderedPlaylist), pixelSize: 88, library: library)
        let afterDisableAlbumKey = CarPlayHomeContent.artworkCacheKey(.album(album), pixelSize: 88, library: library)
        XCTAssertNotEqual(afterDisablePlaylistKey, afterReorderKey)
        XCTAssertNotEqual(afterDisableAlbumKey, initialAlbumKey)

        // In-place re-scrape (.primuseArtworkDidInvalidate) clears cached renders and bumps the key.
        CarPlayRenderedArtwork.store(UIImage(), forKey: afterDisableAlbumKey)
        NotificationCenter.default.post(
            name: .primuseArtworkDidInvalidate,
            object: nil,
            userInfo: ["tokens": [album.id]]
        )
        XCTAssertNil(CarPlayRenderedArtwork.image(forKey: afterDisableAlbumKey))
        let afterInvalidateAlbumKey = CarPlayHomeContent.artworkCacheKey(.album(album), pixelSize: 88, library: library)
        XCTAssertNotEqual(afterInvalidateAlbumKey, afterDisableAlbumKey)

        // Live CarPlayArtworkUpdates refreshes on .primuseArtworkDidInvalidate token and batch payloads.
        let center = NotificationCenter()
        let updates = CarPlayArtworkUpdates(center: center)
        let owner = NSObject()
        var refreshCount = 0
        updates.bind(
            owner: owner,
            songIDs: CarPlayHomeContent.artworkObservationTokens(.album(album), songIDs: [songB.id])
        ) {
            refreshCount += 1
        }
        center.post(name: .primuseArtworkDidInvalidate, object: nil, userInfo: ["tokens": [album.id]])
        let tokenDeadline = ContinuousClock.now + .seconds(1)
        while refreshCount < 1, ContinuousClock.now < tokenDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(refreshCount, 1)

        center.post(
            name: .primuseArtworkDidInvalidate,
            object: nil,
            userInfo: [ArtworkInvalidationBatch.userInfoKey: ArtworkInvalidationBatch(songIDs: [songB.id], references: [])]
        )
        let batchDeadline = ContinuousClock.now + .seconds(1)
        while refreshCount < 2, ContinuousClock.now < batchDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(refreshCount, 2)
        await library.stopCatalogMirror()
    }

    func testCarPlayArtworkResolvesVisibleSongsOffMainCatalogReader() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayOffMainArtwork-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        CarPlayPlaylistArtworkMemberCache.removeAll()
        let library = MusicLibrary(
            disabledSourceIDs: ["src-disabled"],
            storageDirectory: directory,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        let hidden = Song(
            id: "offmain-hidden",
            title: "Hidden",
            albumTitle: "Album OffMain",
            artistName: "Artist",
            fileFormat: .flac,
            filePath: "/hidden.flac",
            sourceID: "src-disabled"
        )
        let visible = Song(
            id: "offmain-visible",
            title: "Visible",
            albumTitle: "Album OffMain",
            artistName: "Artist",
            fileFormat: .flac,
            filePath: "/visible.flac",
            sourceID: "src-visible"
        )
        library.addSongs([hidden, visible], affectedSourceIDs: ["src-disabled", "src-visible"])
        let playlist = library.createPlaylist(name: "OffMain List", songIDs: [hidden.id, visible.id])
        await library.waitForCatalogMirror()

        let resolvedPlaylistSongs = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongs(
            forPlaylistID: playlist.id,
            limit: 12,
            in: library
        )
        XCTAssertEqual(resolvedPlaylistSongs.map(\.id), [visible.id])

        let resolvedSong = await CarPlayHomeContent.resolveVisibleSong(id: visible.id, in: library)
        XCTAssertEqual(resolvedSong?.id, visible.id)
        let hiddenSong = await CarPlayHomeContent.resolveVisibleSong(id: hidden.id, in: library)
        XCTAssertNil(hiddenSong)

        let albumID = try XCTUnwrap(library.song(id: visible.id)?.albumID)
        let preferredAlbumSong = await CarPlayHomeContent.resolvePreferredAlbumArtworkSong(albumID: albumID, in: library)
        XCTAssertEqual(preferredAlbumSong?.id, visible.id)
        await library.stopCatalogMirror()
    }

    /// 目录刚好答不了时,歌单封面要用的那几首不能记成「没有歌」:能答了要接着给对的。
    func testPlaylistMembersAreNotRememberedAsEmptyWhileTheCatalogCannotAnswer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarPlayBusyMembers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        CarPlayPlaylistArtworkMemberCache.removeAll()
        let library = MusicLibrary(
            storageDirectory: directory, deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        let song = Song(
            id: "busy-member", title: "Paper Lantern", albumTitle: "Night Ferry", artistName: "Mira Vale",
            fileFormat: .flac, filePath: "/lantern.flac", sourceID: "src-visible"
        )
        library.addSongs([song], affectedSourceIDs: ["src-visible"])
        let playlist = library.createPlaylist(name: "Busy", songIDs: [song.id])
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        XCTAssertTrue(host.revisions.isReadable)

        for readsIDs in [true, false] {
            // 目录已经答不了,主线程上的标志还没跟上:这一次读会失败。
            host.mirror.holdUnreadableForTesting(true)
            XCTAssertTrue(host.revisions.isReadable)
            if readsIDs {
                _ = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongIDs(forPlaylistID: playlist.id, in: library)
            } else {
                _ = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongs(forPlaylistID: playlist.id, in: library)
            }
            XCTAssertNotEqual(
                CarPlayPlaylistArtworkMemberCache.cachedVisibleSongIDs(forPlaylistID: playlist.id, in: library), []
            )
            host.mirror.holdUnreadableForTesting(false)
            for _ in 0..<500 where !host.revisions.isReadable { try await Task.sleep(for: .milliseconds(10)) }
            let answered = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongIDs(forPlaylistID: playlist.id, in: library)
            XCTAssertEqual(answered, [song.id])
            CarPlayPlaylistArtworkMemberCache.removeAll()
        }
        await library.stopCatalogMirror()
    }
    #endif
}
