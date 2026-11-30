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
        XCTAssertEqual(first, try catalog.songKeysByStandardTitle(), "the same order the picker sorted before")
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
        XCTAssertEqual(afterAdd, try catalog.songKeysByStandardTitle())
        XCTAssertEqual(afterAdd.count, first.count + 1)
        XCTAssertEqual(order.sorts, 2, "a changed catalog sorts again")

        try catalog.setSourceEnabled(false, sourceID: "b")
        let afterDisable = try order.songKeys(in: catalog)
        XCTAssertEqual(afterDisable, try catalog.songKeysByStandardTitle(), "a disabled source drops out")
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

        let cache = CarPlayNowPlayingNavigationCache()
        var resolvedCallbacks = 0
        let initial = cache.availability(for: song, in: library) {
            resolvedCallbacks += 1
        }
        XCTAssertEqual(initial, .empty, "Cold lookup returns synchronously without blocking on SQLite")

        let deadline = ContinuousClock.now + .seconds(2)
        while resolvedCallbacks == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(resolvedCallbacks, 1)
        let warm = cache.availability(for: song, in: library) { resolvedCallbacks += 1 }
        XCTAssertTrue(warm.hasAlbum)
        XCTAssertTrue(warm.hasArtist)
        XCTAssertTrue(warm.hasLinkedArtists)
        XCTAssertEqual(resolvedCallbacks, 1, "Warm hit must not schedule another resolution")

        library.updateDisabledSourceIDs(["src-nav"])
        await library.waitForCatalogMirror()
        _ = cache.availability(for: song, in: library) { resolvedCallbacks += 1 }
        let disableDeadline = ContinuousClock.now + .seconds(2)
        while resolvedCallbacks < 2, ContinuousClock.now < disableDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterDisable = cache.availability(for: song, in: library) { resolvedCallbacks += 1 }
        XCTAssertFalse(afterDisable.hasAlbum)
        XCTAssertFalse(afterDisable.hasArtist)
        XCTAssertFalse(afterDisable.hasLinkedArtists)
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
    #endif
}
