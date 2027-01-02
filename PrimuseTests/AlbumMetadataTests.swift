import Foundation
import XCTest
import SwiftUI
import UIKit
import Observation
import Vision
import PrimuseKit
@testable import Primuse

final class AlbumMetadataTests: XCTestCase {
    func testDiscAndTrackIdentityMatchesWithinOneRelease() {
        var first = song("first", title: "Intro", track: 1)
        first.discNumber = 1
        var second = song("second", title: "Intro", track: 1)
        second.discNumber = 2
        let tracks = [track("a", title: "Intro", number: 1, disc: 1), track("b", title: "Intro", number: 1, disc: 2)]
        XCTAssertEqual(AlbumMetadataMatching.assignments(songs: [second, first], tracks: tracks), ["first": "a", "second": "b"])
    }

    func testAmbiguousTitlesAndDuplicateFilesStayUnmatched() {
        let local = song("local", title: "Intro")
        let tracks = [track("a", title: "Intro", number: 1, disc: 1), track("b", title: "Intro", number: 1, disc: 2)]
        XCTAssertTrue(AlbumMetadataMatching.assignments(songs: [local], tracks: tracks).isEmpty)
        XCTAssertTrue(AlbumMetadataMatching.assignments(songs: [local, song("copy", title: "Intro")], tracks: [tracks[0]]).isEmpty)
    }

    func testWrongDurationAndConflictingTitleNeverMatchByPositionAlone() {
        var local = song("local", title: "Wrong Version", track: 1)
        local.duration = 180
        XCTAssertTrue(AlbumMetadataMatching.assignments(songs: [local], tracks: [track("a", title: "Intro", number: 1)]).isEmpty)
        local.title = "Intro"
        var remote = track("a", title: "Intro", number: 1)
        remote.durationMs = 260_000
        XCTAssertTrue(AlbumMetadataMatching.assignments(songs: [local], tracks: [remote]).isEmpty)
    }

    func testNumberOnlyFilenameCanUseTrackOrderWithoutZippingSelections() {
        let local = song("local", title: "Track 02", track: 2)
        XCTAssertEqual(AlbumMetadataMatching.assignments(songs: [local], tracks: [track("a", title: "First", number: 1), track("b", title: "Second", number: 2)]), ["local": "b"])
    }

    func testProposalApplicationKeepsPhysicalAudioFieldsAndAlbumArtist() {
        let local = song("local", title: "Old", track: 1)
        var remote = track("a", title: "New", number: 2)
        remote.artist = "Guest"
        remote.albumArtist = "Various Artists"
        remote.album = "Compilation"
        remote.durationMs = 200_000
        let proposals = AlbumMetadataMatching.proposals(song: local, track: remote)
        let updated = BatchTagEditService.song(local, applying: proposals)
        XCTAssertEqual(updated.title, "New")
        XCTAssertEqual(updated.albumTitle, "Compilation")
        XCTAssertEqual(updated.artistName, "Guest")
        XCTAssertEqual(updated.albumArtistName, "Various Artists")
        XCTAssertEqual(updated.duration, local.duration)
        XCTAssertEqual(updated.filePath, local.filePath)
        XCTAssertEqual(updated.fileFormat, local.fileFormat)
    }

    @MainActor
    func testUntaggedArtistAlbumFoldersAreSeparateAndDiscFoldersStayTogether() {
        var first = song("a", title: "First")
        first.filePath = "/Artist/Album A/CD1/01.flac"
        var second = song("b", title: "Second")
        second.filePath = "/Artist/Album A/CD2/01.flac"
        var third = song("c", title: "Third")
        third.filePath = "/Artist/Album B/01.flac"
        let groups = AlbumMetadataGroup.groups(for: [third, second, first, first])
        XCTAssertEqual(groups.map(\.title), ["Album A", "Album B"])
        XCTAssertEqual(groups.map { $0.songs.count }, [2, 1])
        XCTAssertEqual(groups.map(\.artist), ["Artist", "Artist"])
    }

    /// Apple Music 资料库的歌写不进源,匹配结果存在 Primuse,同样能整张匹配。
    @MainActor
    func testAppleMusicSongsAreGroupedForMatching() {
        let songs = ["i.one", "i.two"].enumerated().map { index, itemID in
            Song(id: itemID, title: "Track \(index + 1)", albumTitle: "Album", artistName: "Artist",
                 albumArtistName: "Artist", trackNumber: index + 1, duration: 180, fileFormat: .aac,
                 filePath: itemID, sourceID: AppleMusicLibraryIdentity.sourceID)
        }
        let groups = AlbumMetadataGroup.groups(for: songs)
        XCTAssertEqual(groups.map(\.title), ["Album"])
        XCTAssertEqual(groups.first?.songs.map(\.id), ["i.one", "i.two"])
    }

    func testITunesSearchesAlbumsAndFetchesOnlyTheirTracks() async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let scraper = ITunesScraper(session: session, requestExecutor: RequestExecutor())
        let albums = try await scraper.searchAlbums(title: "Album", artist: "Artist", limit: 20)
        XCTAssertEqual(albums.map(\.externalID), ["42"])
        let tracks = try await scraper.albumTracks(externalID: "42")
        XCTAssertEqual(tracks.map(\.externalId), ["101", "102"])
        XCTAssertEqual(tracks.map(\.discNumber), [1, 2])
        XCTAssertEqual(tracks.map(\.albumArtist), ["Album Artist", "Album Artist"])
    }

    @MainActor
    func testSameNamedAlbumsInDifferentArtistFoldersStaySeparate() {
        var first = song("first", title: "First")
        first.albumTitle = "Greatest Hits"
        first.filePath = "/Artist A/Greatest Hits/CD1/01.flac"
        var second = song("second", title: "Second")
        second.albumTitle = "Greatest Hits"
        second.filePath = "/Artist A/Greatest Hits/CD2/01.flac"
        var other = song("other", title: "Other")
        other.albumTitle = "Greatest Hits"
        other.filePath = "/Artist B/Greatest Hits/01.flac"
        let groups = AlbumMetadataGroup.groups(for: [first, second, other])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first { $0.artist == "Artist A" }?.songs.map(\.id), ["first", "second"])
        XCTAssertEqual(groups.first { $0.artist == "Artist B" }?.songs.map(\.id), ["other"])
    }

    @MainActor
    func testCombinedGroupMergesSeparateSinglesAndProposalsFallBackToSelectedAlbum() {
        var singleA = song("a", title: "Opening")
        singleA.albumTitle = "Opening - Single"
        singleA.artistName = "Artist A"
        singleA.discNumber = 1
        singleA.trackNumber = 1
        singleA.filePath = "/Singles/Opening.flac"

        var singleB = song("b", title: "Finale")
        singleB.albumTitle = "Finale - Single"
        singleB.artistName = "Artist A"
        singleB.discNumber = 1
        singleB.trackNumber = 1
        singleB.filePath = "/Other/Finale.flac"

        XCTAssertEqual(AlbumMetadataGroup.groups(for: [singleA, singleB]).count, 2)
        let combined = AlbumMetadataGroup.combined(for: [singleA, singleB, singleA])
        XCTAssertEqual(combined?.songs.map(\.id), ["a", "b"])
        XCTAssertEqual(combined?.artist, "Artist A")

        let tracks = [
            track("t1", title: "Opening", number: 2, disc: 1),
            track("t2", title: "Finale", number: 4, disc: 2),
        ]
        let matched = AlbumMetadataMatching.assignments(songs: [singleA, singleB], tracks: tracks)
        XCTAssertEqual(matched, ["a": "t1", "b": "t2"])

        let album = ScraperAlbum(
            externalID: "alb-1",
            source: .itunes,
            title: "Full Album",
            artist: "Artist A",
            year: 2026,
            trackCount: 12,
            edition: nil
        )
        let proposals = AlbumMetadataMatching.proposals(song: singleB, track: tracks[1], album: album)
        let updated = BatchTagEditService.song(singleB, applying: proposals)
        XCTAssertEqual(updated.albumTitle, "Full Album")
        XCTAssertEqual(updated.albumArtistName, "Artist A")
        XCTAssertEqual(updated.year, 2026)
        XCTAssertEqual(updated.discNumber, 2)
        XCTAssertEqual(updated.trackNumber, 4)
    }

    func testMusicBrainzKeepsReleaseTrackIDsAndMultipleDiscs() async throws {
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let scraper = MusicBrainzScraper(session: session, requestExecutor: RequestExecutor())
        let albums = try await scraper.searchAlbums(title: "Album", artist: "Artist", limit: 20)
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums.first?.trackCount, 2)
        let tracks = try await scraper.albumTracks(externalID: try XCTUnwrap(albums.first?.externalID))
        XCTAssertEqual(tracks.map(\.externalId), ["release-track-1", "release-track-2"])
        XCTAssertEqual(tracks.map(\.discNumber), [1, 2])
        XCTAssertEqual(tracks.map(\.artist), ["Guest", "Album Artist"])
        XCTAssertEqual(tracks.map(\.albumArtist), ["Album Artist", "Album Artist"])
    }

    @MainActor
    func testAlbumSearchSheetFitsPortraitAndLandscape() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        var local = song("local", title: "Intro", track: 1)
        local.albumTitle = "The Quiet Side of the Harbor"
        local.artistName = "Harbor Band"
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            let window = try show(AlbumMetadataView(songs: [local]).environment(library), size: size)
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(250))
            attach(window, name: "album-search-\(Int(size.width))")
        }
    }

    @MainActor
    func testMatchingRowsShowDiscFoldersForIdenticalFilenames() async throws {
        var first = song("first", title: "01.flac", track: 1)
        first.filePath = "/Artist/Album/CD1/01.flac"
        var second = song("second", title: "01.flac", track: 1)
        second.filePath = "/Artist/Album/CD2/01.flac"
        let tracks = [track("a", title: "Intro", number: 1, disc: 1), track("b", title: "Intro", number: 1, disc: 2)]
        let view = NavigationStack {
            List {
                AlbumMetadataTrackRow(song: first, ordinal: 1, tracks: tracks, assignments: .constant(["first": "a"]))
                AlbumMetadataTrackRow(song: second, ordinal: 2, tracks: tracks, assignments: .constant([:]))
            }.navigationTitle("album_metadata_match")
        }
        let window = try show(view, size: CGSize(width: 390, height: 844))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(250))
        attach(window, name: "album-matching-disc-folders")
    }

    @MainActor
    func testLoadingLibraryAllowsTabSwitchingAndKeepsSelectionWhenPublished() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let probe = LoadingNavigationProbe()
        let view = TabView(selection: Binding(get: { probe.selection }, set: { probe.selection = $0 })) {
            LibraryReadyContent {
                Text("Loaded Library").onAppear { probe.libraryAppeared = true }
            }.tabItem { Label("home_title", systemImage: "house") }.tag(0)
            Text("Settings").onAppear { probe.settingsAppeared = true }
                .tabItem { Label("settings_title", systemImage: "gearshape") }.tag(1)
        }
        .environment(library)
        .environment(AppServices.shared.playerService)
        .environment(AppServices.shared.sourcesStore)
        let window = try show(view, size: CGSize(width: 390, height: 844))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(probe.libraryAppeared)
        attach(window, name: "startup-navigation-before-library")
        probe.selection = 1
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(probe.settingsAppeared)
        library.publish(await MusicLibrary.prepareStartup(storageDirectory: directory))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(probe.selection, 1)
        probe.selection = 0
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(probe.libraryAppeared)
    }

    @MainActor
    func testCachedHomeAndLibraryHubRenderWhileTheCatalogueIsStillPreparing() async throws {
        let count = min(500_000, max(2, Int(ProcessInfo.processInfo.environment["PRIMUSE_HARNESS_SONGS"] ?? "") ?? 240))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Presentation-\(UUID())")
        let suite = "Presentation-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let album = Album(id: "tail-album", title: "Cobalt Atlas", songCount: 1, sourceID: "source")
        let tail = String(count - 1)
        try await Task.detached {
            let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
            for start in stride(from: 0, to: count, by: 2_000) {
                let songs = (start..<min(count, start + 2_000)).map { i in
                    Song(id: String(i), title: "Track \(i)", albumID: i == count - 1 ? album.id : nil,
                         albumTitle: i == count - 1 ? album.title : nil, duration: 180,
                         fileFormat: .mp3, filePath: "/Fixture/\(i).mp3", sourceID: "source")
                }
                try store.apply(upserts: songs, deletingIDs: [])
            }
            try store.markMigrationCompleted(version: 10)
        }.value
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(MusicSource(id: "source", name: "Fixture", type: .local))
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("A presentation cache must not start playback") })
        let cache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
        await cache.save(.init(version: PersistedHomeSnapshot.currentVersion, dayStamp: 20261119,
            visibleSongCount: count, visibleAlbumCount: 1, visibleArtistCount: 0, recentSongIDs: [], heroSongIDs: [],
            recentlyAddedAlbums: [.init(albumID: album.id, artworkSongID: tail, preview: album)], recommendations: []))
        defaults.set(false, forKey: "primuse.home.showHero")
        let order = [.recentlyAdded] + HomeSectionConfiguration.defaultOrder.filter { $0 != .recentlyAdded }
        defaults.set(HomeSectionConfiguration.encode(order), forKey: HomeSectionConfiguration.orderKey)
        let model = HomeView.Model()
        await model.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
        XCTAssertTrue(model.isPrepared)
        XCTAssertTrue(library.songs.isEmpty)
        let home = startupLibraryView(HomeView(model: model, openLibrarySongs: {}, initialSnapshotCache: cache),
            library: library, sources: sources, player: player, defaults: defaults, directory: directory)
            .environment(AppServices.shared.updateChecker).environment(\.scenePhase, .inactive)
        let homeStart = ProcessInfo.processInfo.systemUptime
        let homeWindow = try show(home, size: CGSize(width: 430, height: 880))
        defer { homeWindow.isHidden = true; homeWindow.rootViewController = nil }
        for _ in 0..<160 where !model.isPrepared { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(model.isPrepared)
        let homeCapture = try await observedContent(in: homeWindow, since: homeStart, name: "cached-home-preparing") {
            $0.localizedCaseInsensitiveContains("CobaltAtlas")
        }
        homeWindow.isHidden = true
        homeWindow.rootViewController = nil

        let validStamp = await library.presentationCacheStamp()
        let stamp = try XCTUnwrap(validStamp)
        let scope = LibraryHubStartupPreview.Scope(sources: ["source"], artistMode: ArtistBrowseMode.allArtists.rawValue,
                                                  hidesSingleOnlyAlbumArtists: false)
        let hubCache = LibraryHubStartupPreview(scope: scope, stamp: stamp, counts: ["songs": count, "albums": 1],
                                               chapters: 0, coverSongIDs: ["songs": [tail]])
        defaults.set(try XCTUnwrap(hubCache.encoded()), forKey: LibraryHubStartupPreview.storageKey)
        let hub = startupLibraryView(LibraryView(), library: library, sources: sources, player: player,
                                     defaults: defaults, directory: directory)
        let hubStart = ProcessInfo.processInfo.systemUptime
        let hubWindow = try show(hub, size: CGSize(width: 430, height: 880))
        defer { hubWindow.isHidden = true; hubWindow.rootViewController = nil }
        let hubCapture = try await observedContent(in: hubWindow, since: hubStart, name: "cached-library-hub-preparing") {
            $0.replacingOccurrences(of: ",", with: "").contains(String(count)) && !$0.contains("准备资料库")
        }
        XCTAssertFalse(library.isReady)
        XCTAssertTrue(library.songs.isEmpty)
        sources.setEnabledOnThisDevice("source", false)
        let hiddenWindow = try show(home, size: CGSize(width: 430, height: 880))
        defer { hiddenWindow.isHidden = true; hiddenWindow.rootViewController = nil }
        XCTAssertFalse(try recognizedText(hiddenWindow, name: "cached-home-source-disabled")
            .localizedCaseInsensitiveContains("CobaltAtlas"))
        let disabled = HomeView.Model()
        await disabled.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
        XCTAssertFalse(disabled.isPrepared)
        print("PRESENTATION_CACHE_FRAME songs=\(count) homeSeconds=\(homeCapture) hubObservedBySeconds=\(hubCapture)")
    }

    /// Without a prewarm, Home's own cached read fills the model. That content must disappear with its source
    /// on the very next frame, before any refresh task has had a chance to run.
    @MainActor
    func testCachedHomeWithoutPrewarmHidesADisabledSourceOnTheFirstFrame() async throws {
        let suite = "HomeFallback-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let album = Album(id: "cached-album", title: "Cobalt Atlas", songCount: 1, sourceID: "source")
        let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
        try store.replaceAll(with: [
            Song(id: "cached", title: "Track", albumID: album.id, albumTitle: album.title, duration: 180,
                 fileFormat: .mp3, filePath: "/Fixture/cached.mp3", sourceID: "source")
        ])
        try store.markMigrationCompleted(version: 10)
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(MusicSource(id: "source", name: "Fixture", type: .local))
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("A presentation cache must not start playback") })
        let cache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
        await cache.save(.init(version: PersistedHomeSnapshot.currentVersion, dayStamp: 20261119,
            visibleSongCount: 1, visibleAlbumCount: 1, visibleArtistCount: 0, recentSongIDs: [], heroSongIDs: [],
            recentlyAddedAlbums: [.init(albumID: album.id, artworkSongID: "cached", preview: album)], recommendations: []))
        defaults.set(false, forKey: "primuse.home.showHero")
        let order = [.recentlyAdded] + HomeSectionConfiguration.defaultOrder.filter { $0 != .recentlyAdded }
        defaults.set(HomeSectionConfiguration.encode(order), forKey: HomeSectionConfiguration.orderKey)

        let model = HomeView.Model()
        let size = CGSize(width: 430, height: 880)
        let home = startupLibraryView(HomeView(model: model, openLibrarySongs: {}, initialSnapshotCache: cache),
            library: library, sources: sources, player: player, defaults: defaults, directory: directory)
            .environment(AppServices.shared.updateChecker).environment(\.scenePhase, .inactive)
        let loadingWindow = try show(home, size: size)
        await waitUntilPrepared(model)
        loadingWindow.isHidden = true
        loadingWindow.rootViewController = nil
        guard model.isPrepared else { return XCTFail("The cached read never prepared Home") }
        XCTAssertFalse(library.isReady)

        // Nothing below suspends, so each capture is a new page's first frame over the same model.
        func firstFrame(_ name: String) throws -> String {
            let window = try show(home, size: size)
            defer { window.isHidden = true; window.rootViewController = nil }
            return try recognizedText(window, name: name)
        }
        let enabled = try firstFrame("cached-home-fallback-enabled")
        XCTAssertTrue(enabled.localizedCaseInsensitiveContains("CobaltAtlas"), enabled)
        sources.setEnabledOnThisDevice("source", false)
        let disabled = try firstFrame("cached-home-fallback-source-disabled")
        XCTAssertFalse(disabled.localizedCaseInsensitiveContains("CobaltAtlas"), disabled)
        XCTAssertTrue(model.isPrepared, "The scope check must hide the content, not a refresh that already ran")
        sources.setEnabledOnThisDevice("source", true)
        let restored = try firstFrame("cached-home-fallback-source-restored")
        XCTAssertTrue(restored.localizedCaseInsensitiveContains("CobaltAtlas"), restored)
        XCTAssertFalse(library.isReady)
    }

    /// A scope input that changes while the cached songs are being read must repeat the read, not drop it.
    @MainActor
    func testPrewarmRepeatsAReadWhoseScopeChangedMeanwhile() async throws {
        let suite = "HomeScopeChange-\(UUID())"
        let defaults = try XCTUnwrap(ForYouSwitchedOffAfterFirstRead(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let album = Album(id: "cached-album", title: "Cobalt Atlas", songCount: 1, sourceID: "source")
        var cached = song("cached", title: "Track")
        cached.albumID = album.id
        let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
        try store.replaceAll(with: [cached])
        try store.markMigrationCompleted(version: 10)
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(MusicSource(id: "source", name: "Fixture", type: .local))
        let cache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
        await cache.save(.init(version: PersistedHomeSnapshot.currentVersion, dayStamp: 20261119,
            visibleSongCount: 1, visibleAlbumCount: 1, visibleArtistCount: 0, recentSongIDs: [], heroSongIDs: [],
            recentlyAddedAlbums: [.init(albumID: album.id, artworkSongID: cached.id, preview: album)], recommendations: []))

        let model = HomeView.Model()
        await model.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
        XCTAssertTrue(model.isPrepared)
        XCTAssertEqual(model.snapshot.recentlyAddedAlbums.map(\.album.title), [album.title])
        XCTAssertGreaterThanOrEqual(defaults.reads, 4, "Each attempt reads the setting before and after the songs")
        XCTAssertFalse(library.isReady)
    }

    /// Inputs that keep changing must not keep the catalogue busy, whether or not the songs can be read.
    @MainActor
    func testPrewarmStopsRepeatingWhileItsScopeKeepsChanging() async throws {
        for readable in [true, false] {
            let suite = "HomeScopeChurn-\(UUID())"
            let defaults = try XCTUnwrap(ForYouFlippedOnEveryRead(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let album = Album(id: "cached-album", title: "Cobalt Atlas", songCount: 1, sourceID: "source")
            var cached = song("cached", title: "Track")
            cached.albumID = album.id
            if readable {
                let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
                try store.replaceAll(with: [cached])
                try store.markMigrationCompleted(version: 10)
            }
            let library = MusicLibrary.makePreparing(storageDirectory: directory)
            let sources = SourcesStore(storageDirectoryURL: directory)
            sources.add(MusicSource(id: "source", name: "Fixture", type: .local))
            let cache = HomeInitialSnapshotCacheStore(directory: directory, defaultsSuite: suite)
            await cache.save(.init(version: PersistedHomeSnapshot.currentVersion, dayStamp: 20261119,
                visibleSongCount: 1, visibleAlbumCount: 1, visibleArtistCount: 0, recentSongIDs: [], heroSongIDs: [],
                recentlyAddedAlbums: [.init(albumID: album.id, artworkSongID: cached.id, preview: album)], recommendations: []))

            let model = HomeView.Model()
            let cancelled = Task {
                await model.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
            }
            cancelled.cancel()
            await cancelled.value
            XCTAssertEqual(defaults.reads, 0, "A cancelled prewarm must not start a read")

            await model.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
            XCTAssertEqual(defaults.reads, 6, "Three attempts, each reading the setting before and after the songs")
            XCTAssertFalse(model.isPrepared, "Songs read for an outdated scope must not be shown")

            // Giving up is not final: once the inputs settle, the next visit reads again.
            defaults.settlesAfter = 0
            await model.prewarm(library: library, sources: sources, cache: cache, defaults: defaults)
            XCTAssertEqual(model.isPrepared, readable)
            XCTAssertEqual(model.snapshot.recentlyAddedAlbums.map(\.album.title), readable ? [album.title] : [])
            XCTAssertFalse(library.isReady)
        }
    }

    @MainActor
    func testStartupShowsCategoriesAndOnlyPreviewsSongsInsideTheSongPage() async throws {
        let suite = "StartupDestinationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
        var chapter = song("chapter", title: "Hidden Chapter")
        chapter.genre = "Audiobook"
        var disabled = song("disabled", title: "Disabled Sentinel")
        disabled.sourceID = "disabled-source"
        try store.replaceAll(with: [song("startup", title: "Startup Sentinel"), chapter, disabled])
        try store.markMigrationCompleted(version: 10)
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(MusicSource(id: "source", name: "Startup Source", type: .local))
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Startup rendering must not play audio") }
        )

        for size in [CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768)] {
            for section: LibrarySection? in [nil, .albums, .songs] {
                let view = startupLibraryView(
                    LibraryView(rootSection: section), library: library,
                    sources: sources, player: player, defaults: defaults, directory: directory
                )
                let window = try show(view, size: size)
                defer { window.isHidden = true; window.rootViewController = nil }
                try await Task.sleep(for: .milliseconds(800))
                let text = try recognizedText(window, name: "startup-\(section?.rawValue ?? "home")-\(Int(size.width))")
                XCTAssertFalse(library.isReady)
                XCTAssertFalse(text.contains("StartupSentinel"), text)
                XCTAssertFalse(text.contains("HiddenChapter"), text)
                XCTAssertFalse(text.contains("DisabledSentinel"), text)
                XCTAssertTrue(text.contains(section == .songs ? "歌曲" : section == .albums ? "专辑" : "资料库"), text)
                if section == nil {
                    XCTAssertTrue(text.contains("准备资料库"), text)
                    XCTAssertTrue(text.contains("专辑"), text)
                    XCTAssertTrue(text.contains("艺术家"), text)
                }
            }
        }
    }

    @MainActor
    func testIndependentDestinationsDoNotWaitForTheSongLibrary() async throws {
        let suite = "StartupIndependentDestinations.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        for section in [LibrarySection.radio, .podcasts] {
            let view = LibraryReadyContent(startupSection: section) {
                Text(verbatim: "READY CONTENT")
            }
            .environment(library).environment(sources).environment(AppServices.shared.playerService)
            let window = try show(view, size: CGSize(width: 390, height: 844))
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(200))
            let text = try recognizedText(window, name: "startup-independent-\(section.rawValue)")
            XCTAssertFalse(library.isReady)
            XCTAssertTrue(text.contains("READYCONTENT"), text)
        }
    }

    @MainActor
    func testSourceCardShowsHealthyPendingCountsAndKeepsIdleSourcesQuiet() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceProgress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs((0..<694).map {
            Song(id: "pending-\($0)", title: "Pending \($0)", fileFormat: .flac,
                 filePath: "pending-\($0).flac", sourceID: "pending-source")
        })
        await library.waitForPendingIndex()
        let backfill = MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["pending-source"] }, storageDirectory: directory
        )
        await backfill.refreshStatusSnapshotOffMain()
        XCTAssertEqual(backfill.sourceStatusSummary(forSource: "pending-source").activeQueueCount, 694)
        XCTAssertEqual(backfill.sourceStatusSummary(forSource: "pending-source").cardProblemCount, 0)
        let view = VStack {
            SourceMetadataStatusCard(sourceID: "pending-source", openDetails: {}) { EmptyView() }
            SourceMetadataStatusCard(sourceID: "idle-source", openDetails: {}) {
                Text(verbatim: "IDLE SOURCE")
            }
        }.padding().environment(backfill)
        let window = try show(view, size: CGSize(width: 390, height: 844))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(200))
        let text = try recognizedText(window, name: "source-progress-without-failures")
        XCTAssertTrue(text.contains("694"), text)
        XCTAssertTrue(text.contains("IDLESOURCE"), text)
        _ = await library.persistNowAndWait()
    }

    @MainActor
    func testRememberedLibraryDetailWaitsForPublicationAndYieldsToNavigation() async throws {
        for navigationOverride: LibrarySection? in [nil, .albums] {
            let suite = "StartupRestorationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            var local = song("restored", title: "Restored Track")
            local.albumTitle = "Restored Album"
            local.artistName = "Archive Artist"
            local.albumArtistName = "Archive Artist"
            MusicLibrary.fillDerivedIDs(&local)
            let pageID = "album:\(try XCTUnwrap(local.albumID))"
            defaults.set(pageID, forKey: "primuse.navigation.libraryPage.v1")
            let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
            try store.replaceAll(with: [local])
            try store.markMigrationCompleted(version: 10)
            let library = MusicLibrary.makePreparing(storageDirectory: directory)
            let sources = SourcesStore(storageDirectoryURL: directory)
            sources.add(MusicSource(id: "source", name: "Startup Source", type: .local))
            let player = AudioPlayerService(
                library: library,
                playbackSettings: PlaybackSettingsStore(defaults: defaults),
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                activateAudioSession: { _ in XCTFail("Restoring navigation must not play audio") }
            )
            let probe = LoadingNavigationProbe()
            let view = startupLibraryView(
                LibraryView(deepLink: Binding(get: { probe.deepLink }, set: { probe.deepLink = $0 }),
                            onActiveSectionChange: { probe.activeSection = $0 }),
                library: library, sources: sources, player: player, defaults: defaults, directory: directory
            )
            let window = try show(view, size: CGSize(width: 390, height: 844))
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(defaults.string(forKey: "primuse.navigation.libraryPage.v1"), pageID)
            if let navigationOverride {
                probe.deepLink = .section(navigationOverride)
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertEqual(probe.activeSection, navigationOverride)
                XCTAssertEqual(defaults.string(forKey: "primuse.navigation.libraryPage.v1"), "section:\(navigationOverride.rawValue)")
            }
            library.publish(await MusicLibrary.prepareStartup(storageDirectory: directory))
            await library.whenUsable()
            await library.waitForCatalogMirror()
            XCTAssertTrue(library.isReady)
            try await waitForLibraryPush(in: window)
            let text = try recognizedText(window, name: "startup-restored-\(navigationOverride?.rawValue ?? "album")")
            XCTAssertFalse(text.contains("准备资料库"), text)
            if let navigationOverride {
                XCTAssertEqual(probe.activeSection, navigationOverride)
                XCTAssertEqual(defaults.string(forKey: "primuse.navigation.libraryPage.v1"), "section:\(navigationOverride.rawValue)")
            } else {
                XCTAssertEqual(defaults.string(forKey: "primuse.navigation.libraryPage.v1"), pageID)
                XCTAssertTrue(text.contains("RestoredAlbum"), text)
            }
        }
    }

    /// The first screens can be browsed while the library is still being read. Whatever the listener opened
    /// meanwhile stays when it is ready: it is not closed, and the page left last time no longer replaces it.
    @MainActor
    func testPagesOpenedWhileTheLibraryWasPreparingStayAfterPublication() async throws {
        for opensPlainPage in [true, false] {
            let suite = "StartupOpenedPages.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            var local = song("restorable", title: "Restorable Track")
            local.albumTitle = "Restorable Album"
            local.artistName = "Archive Artist"
            local.albumArtistName = "Archive Artist"
            MusicLibrary.fillDerivedIDs(&local)
            let restorable = Album(id: try XCTUnwrap(local.albumID), title: "Restorable Album", songCount: 1, sourceID: "source")
            defaults.set("album:\(restorable.id)", forKey: "primuse.navigation.libraryPage.v1")
            let store = try IncrementalSongStore(path: directory.appendingPathComponent("library-songs.sqlite").path)
            try store.replaceAll(with: [local])
            try store.markMigrationCompleted(version: 10)
            let library = MusicLibrary.makePreparing(storageDirectory: directory)
            let sources = SourcesStore(storageDirectoryURL: directory)
            sources.add(MusicSource(id: "source", name: "Startup Source", type: .local))
            let player = AudioPlayerService(
                library: library,
                playbackSettings: PlaybackSettingsStore(defaults: defaults),
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
                activateAudioSession: { _ in XCTFail("Browsing must not play audio") }
            )
            let view = startupLibraryView(LibraryView(), library: library, sources: sources, player: player,
                                          defaults: defaults, directory: directory)
                .environment(\.allowsSidebarLayout, false)
            let window = try show(view, size: CGSize(width: 390, height: 844))
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(600))
            let stack = try XCTUnwrap(window.rootViewController.flatMap { navigationStack(in: $0) })
            XCTAssertEqual(stack.viewControllers.count, 1, "Nothing can be restored before the library is ready")

            if opensPlainPage {
                // A collected folder or book on the overview: a plain link, outside the navigation path.
                NavigationStackDebugPage.open("Attic Shelf", in: "library")
            } else {
                // One album, then another one from it: both are in the path.
                LibraryDebugNavigation.push(Album(id: "attic", title: "Attic Tapes", songCount: 1, sourceID: "source"), in: .albums)
                LibraryDebugNavigation.push(restorable, in: .albums)
            }
            let opened = opensPlainPage ? 2 : 3
            for _ in 0..<150 where stack.viewControllers.count != opened || stack.transitionCoordinator != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(stack.viewControllers.count, opened)
            let page = try XCTUnwrap(stack.topViewController)
            XCTAssertFalse(library.isReady)

            library.publish(await MusicLibrary.prepareStartup(storageDirectory: directory))
            await library.whenUsable()
            await library.waitForCatalogMirror()
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(stack.viewControllers.count, opened, "plain page: \(opensPlainPage)")
            XCTAssertTrue(stack.topViewController === page, "plain page: \(opensPlainPage)")
        }
    }

    @MainActor
    private func navigationStack(in controller: UIViewController) -> UINavigationController? {
        if let navigation = controller as? UINavigationController { return navigation }
        return controller.children.lazy.compactMap { self.navigationStack(in: $0) }.first
    }

    /// Wakes on the model's own change notification. The timeout only bounds a read that never succeeds.
    @MainActor
    private func waitUntilPrepared(_ model: HomeView.Model) async {
        while !model.isPrepared {
            let changed = XCTestExpectation(description: "Home preparation changed")
            withObservationTracking { _ = model.isPrepared } onChange: { changed.fulfill() }
            guard await XCTWaiter.fulfillment(of: [changed], timeout: 10) == .completed else { return }
        }
    }

    @MainActor
    private func waitForLibraryPush(in window: UIWindow) async throws {
        func navigationController(in controller: UIViewController) -> UINavigationController? {
            if let navigation = controller as? UINavigationController { return navigation }
            return controller.children.lazy.compactMap { navigationController(in: $0) }.first
        }
        let root = try XCTUnwrap(window.rootViewController)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let navigation = navigationController(in: root),
               navigation.viewControllers.count == 2,
               navigation.visibleViewController === navigation.topViewController,
               navigation.topViewController?.view.window === window,
               navigation.transitionCoordinator == nil {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let navigation = try XCTUnwrap(navigationController(in: root))
        XCTAssertEqual(navigation.viewControllers.count, 2, "The remembered destination must finish pushing")
        XCTAssertTrue(navigation.visibleViewController === navigation.topViewController)
        XCTAssertTrue(navigation.topViewController?.view.window === window)
        XCTAssertNil(navigation.transitionCoordinator, "Library restoration must not leave a transition pending")
    }

    @MainActor
    private func startupLibraryView<Content: View>(
        _ content: Content, library: MusicLibrary, sources: SourcesStore,
        player: AudioPlayerService, defaults: UserDefaults, directory: URL
    ) -> some View {
        let services = AppServices.shared
        return content
            .environment(library).environment(sources).environment(player)
            .environment(RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")))
            .environment(services.sourceManager).environment(services.scanService)
            .environment(services.metadataBackfill).environment(services.scraperService)
            .environment(services.scraperSettingsStore).environment(services.themeService)
            .environment(services.batchRemoval).environment(services.musicIntelligence)
            .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
            .environment(\.appNavigationMode, .standard)
            .defaultAppStorage(defaults)
    }

    @MainActor
    private func recognizedText(_ window: UIWindow, name: String) throws -> String {
        let image = capture(window)
        attach(image, name: name)
        return try recognize(image)
    }

    @MainActor
    private func observedContent(in window: UIWindow, since start: TimeInterval, name: String,
                                 matching: (String) -> Bool) async throws -> TimeInterval {
        while true {
            try await Task.sleep(for: .milliseconds(35))
            let image = capture(window)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let text = try recognize(image)
            if matching(text) || elapsed >= 4 {
                attach(image, name: name)
                XCTAssertTrue(matching(text), "Expected content in \(name); last visible text: \(text)")
                return elapsed
            }
        }
    }

    @MainActor
    private func capture(_ window: UIWindow) -> UIImage {
        window.layoutIfNeeded()
        return UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    private func attach(_ image: UIImage, name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func recognize(_ image: UIImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined().filter { !$0.isWhitespace }
    }

    @MainActor
    private func show<V: View>(_ view: V, size: CGSize) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        return window
    }

    @MainActor
    private func attach(_ window: UIWindow, name: String) {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { context in
            window.layer.render(in: context.cgContext)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func fixtureSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AlbumMetadataURLProtocol.self]
        return URLSession(configuration: config)
    }

    // MARK: - 专辑艺术家单独改 (#734)

    /// 标签编辑里两项各写各的：只改专辑艺术家不动歌曲艺术家，改了艺术家也不会背着用户改专辑艺术家。
    @MainActor
    func testAlbumArtistIsEditedApartFromTheSongArtist() {
        var original = song("a", title: "Tide")
        original.artistName = "Mira Stone"; original.albumArtistName = "Mira Stone"
        func saved(artist: String, albumArtist: String) -> Song {
            let edits = TagEditorView.metadataEdits(for: original, fileName: "a.flac", fields: [(.artist, artist), (.albumArtist, albumArtist)])
            return BatchTagEditService.song(original, applying: edits, albumArtistFollowsArtist: false)
        }
        func changed(_ song: Song) -> Set<TagMetadataWritebackField> {
            TagMetadataWritebackField.changedFields(from: original, to: song, includesCover: false)
        }
        let moved = saved(artist: "Mira Stone", albumArtist: " The Quiet Pier ")
        XCTAssertEqual(moved.artistName, "Mira Stone")
        XCTAssertEqual(moved.albumArtistName, "The Quiet Pier")
        XCTAssertEqual(changed(moved), [.albumArtist])
        let guest = saved(artist: "Mira Stone feat. Ada Reed", albumArtist: "Mira Stone")
        XCTAssertEqual(guest.albumArtistName, "Mira Stone", "The field on screen said so")
        XCTAssertEqual(changed(guest), [.artist])
        XCTAssertNil(saved(artist: "Mira Stone", albumArtist: "").albumArtistName)

        // 输入艺术家时，原来和它一样的专辑艺术家跟着变；已经另填过的、空着的不动。
        func following(_ albumArtist: String, from old: String, to new: String) -> String {
            TagEditorView.albumArtist(following: albumArtist, artistChangedFrom: old, to: new)
        }
        XCTAssertEqual(following("Mira", from: "Mira", to: "Mira S"), "Mira S")
        XCTAssertEqual(following("The Quiet Pier", from: "Mira", to: "Mira S"), "The Quiet Pier")
        XCTAssertEqual(following("", from: "", to: "M"), "")
    }

    /// 批量编辑里打开了专辑艺术家那一项，就按填的来；没打开时照旧跟着艺术家走。
    func testBatchArtistEditLeavesAnAlbumArtistTheUserSetAlone() {
        var original = song("a", title: "Tide")
        original.artistName = "Mira Stone"; original.albumArtistName = "Mira Stone"
        let artist = TagCleanupProposal(songID: "a", field: .artist, oldValue: "Mira Stone", newValue: "Ada Reed", reason: .assistant)
        XCTAssertEqual(BatchTagEditService.song(original, applying: [artist]).albumArtistName, "Ada Reed")
        XCTAssertEqual(BatchTagEditService.song(original, applying: [artist], albumArtistFollowsArtist: false).albumArtistName, "Mira Stone")
    }

    /// 改完整张专辑的专辑艺术家，专辑归到新的名下，还是一张。
    @MainActor
    func testChangingTheAlbumArtistMovesTheWholeAlbum() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory))
        let songs = ["Mira Stone", "Ada Reed", "Noor Field"].enumerated().map { index, artist in
            Song(id: "s\(index)", title: "Track \(index)", albumTitle: "Low Water", artistName: artist, albumArtistName: "Old Pier",
                 trackNumber: index + 1, duration: 180, fileFormat: .flac, filePath: "/Low Water/\(index).flac", sourceID: "smb")
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        XCTAssertEqual(library.albums.map(\.artistName), ["Old Pier"])
        library.replaceSongs(songs.map { song in
            var updated = BatchTagEditService.song(song, applying: [
                TagCleanupProposal(songID: song.id, field: .albumArtist, oldValue: "Old Pier", newValue: "The Quiet Pier", reason: .assistant)
            ], albumArtistFollowsArtist: false)
            updated.userMetadataEditedAt = Date()
            return updated
        })
        await library.waitForPendingIndex()
        XCTAssertEqual(library.albums.map(\.artistName), ["The Quiet Pier"])
        XCTAssertEqual(songs.map { library.storedSong(id: $0.id)?.artistName }, songs.map(\.artistName))
    }

    private func song(_ id: String, title: String, track: Int? = nil) -> Song {
        Song(id: id, title: title, trackNumber: track, duration: 180, fileFormat: .flac,
             filePath: "/Artist/Album/\(id).flac", sourceID: "source")
    }

    private func track(_ id: String, title: String, number: Int, disc: Int = 1) -> ScraperDetail {
        ScraperDetail(externalId: id, source: .itunes, title: title, trackNumber: number, discNumber: disc, durationMs: 180_000)
    }
}

private final class AlbumMetadataURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let json: String
        if url.host == "itunes.apple.com", url.path == "/search", query.contains(URLQueryItem(name: "entity", value: "album")) {
            json = #"{"resultCount":1,"results":[{"collectionId":42,"collectionName":"Album","artistName":"Album Artist","trackCount":2}]}"#
        } else if url.host == "itunes.apple.com", url.path == "/lookup", query.contains(URLQueryItem(name: "entity", value: "song")) {
            json = #"{"resultCount":4,"results":[{"collectionId":42,"collectionName":"Album","artistName":"Album Artist","trackCount":2},{"collectionId":42,"trackId":101,"trackName":"Intro","artistName":"Guest","trackNumber":1,"discNumber":1},{"collectionId":42,"trackId":102,"trackName":"Intro","trackNumber":1,"discNumber":2},{"collectionId":99,"trackId":999,"trackName":"Other album"}]}"#
        } else if ["/ws/2/release", "/ws/2/release/"].contains(url.path) {
            json = #"{"releases":[{"id":"00112233-4455-6677-8899-aabbccddeeff","title":"Album","track-count":2,"artist-credit":[{"name":"Album Artist"}]}]}"#
        } else if url.path == "/ws/2/release/00112233-4455-6677-8899-aabbccddeeff", query.contains(URLQueryItem(name: "inc", value: "recordings+artist-credits")) {
            json = #"{"id":"00112233-4455-6677-8899-aabbccddeeff","title":"Album","artist-credit":[{"name":"Album Artist"}],"media":[{"position":1,"tracks":[{"id":"release-track-1","title":"Intro","position":1,"artist-credit":[{"name":"Guest"}],"recording":{"id":"same-recording","title":"Intro"}}]},{"position":2,"tracks":[{"id":"release-track-2","title":"Intro","position":1,"recording":{"id":"same-recording","title":"Intro"}}]}]}"#
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Stands in for a setting changed during the startup read, without depending on timing.
private final class ForYouSwitchedOffAfterFirstRead: UserDefaults, @unchecked Sendable {
    private(set) var reads = 0

    override func object(forKey defaultName: String) -> Any? {
        guard defaultName == "primuse.home.showForYou" else { return super.object(forKey: defaultName) }
        reads += 1
        return reads == 1
    }
}

/// Changes the setting on every read, so no attempt ends in the scope it started with. It settles eventually,
/// so that a missing bound fails the test instead of hanging it.
private final class ForYouFlippedOnEveryRead: UserDefaults, @unchecked Sendable {
    private(set) var reads = 0
    var settlesAfter = 60

    override func object(forKey defaultName: String) -> Any? {
        guard defaultName == "primuse.home.showForYou" else { return super.object(forKey: defaultName) }
        reads += 1
        return reads > settlesAfter || reads.isMultiple(of: 2)
    }
}

@MainActor
@Observable
private final class LoadingNavigationProbe {
    var selection = 0
    var libraryAppeared = false
    var settingsAppeared = false
    var deepLink: LibraryDeepLink?
    var activeSection: LibrarySection?
}
