import Foundation
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
import Vision
#endif
import XCTest
@testable import Primuse

/// 6c 单元 4 详情页:艺人页的两排专辑(他发行的、他参与的)与发行分类、专辑页的歌、艺人链接与封面借的那首,
/// 在歌曲模型不在内存里时从曲库目录答,与模型在内存里时逐项相同 —— 一位普通艺人、一位专辑艺人、只当过专辑艺人的
/// 「Various Artists」、只在合辑里唱过的人;模型放掉之后、这次启动没装模型两种状态,不装、不读整库数组。
@MainActor
final class DetailPagesCatalogTests: LibraryReadyCatalogFixture {
    func testArtistReleaseDatesUseLocalMonthAndDayWithoutChangingAlbumIdentity() throws {
        let first = Album(id: "one", title: "A", year: 2000)
        let second = Album(id: "two", title: "Z", year: 2000)
        let variant = Album(id: "edition", title: "Z", year: 2000, version: "Limited")
        let apple = Song(
            id: "cached", title: "Opening", albumID: first.id, albumTitle: first.title,
            fileFormat: .m4a, filePath: "cache", sourceID: AppleMusicLibraryService.systemSourceID
        )
        let local = Song(
            id: "local", title: "Closing", albumID: second.id, albumTitle: second.title,
            fileFormat: .flac, filePath: "/local", sourceID: "nas", dateAdded: .distantFuture
        )
        let albums = [first, second, variant]
        let cached = try XCTUnwrap(ISO8601DateFormatter().date(from: "2000-06-08T00:00:00Z"))
        func dates(_ data: Data) -> [String: ArtistReleaseDate] {
            ArtistReleaseDates.resolve(albums: albums, songs: [apple, local], preferences: data) { song in
                XCTAssertEqual(song.id, apple.id)
                return cached
            }
        }
        let original = dates(Data())
        XCTAssertEqual(original[first.id]?.text, "2000-06-08")
        XCTAssertNil(original[second.id])
        let june = try XCTUnwrap(ArtistReleaseDate(year: 2000, month: 6))
        let december = try XCTUnwrap(ArtistReleaseDate(year: 2000, month: 12, day: 9))
        let a = ArtistReleaseDates.setting(june, for: first.id, in: Data())
        let b = ArtistReleaseDates.setting(december, for: second.id, in: a)
        let adjusted = dates(b)
        XCTAssertEqual(adjusted[first.id]?.text, "2000-06")
        XCTAssertEqual(adjusted[second.id]?.text, "2000-12-09")
        XCTAssertNil(adjusted[variant.id])
        let ordered = albums.sorted { ArtistAlbumShelfPolicy.precedes($0, $1, dates: adjusted) }
        XCTAssertEqual(ordered, [second, first, variant])
        let reset = ArtistReleaseDates.setting(nil, for: first.id, in: b)
        XCTAssertEqual(dates(reset)[first.id], original[first.id])
        XCTAssertEqual(dates(reset)[second.id], december)
        let corrected = Album(id: second.id, title: second.title, year: 2001)
        let next = ArtistReleaseDates.resolve(albums: [corrected], songs: [], preferences: b) { _ in nil }
        XCTAssertNil(next[corrected.id])
    }

    /// 夹具之外:Ada 的一张现场专辑、一张单曲(按专辑名认出分类),Solo 1 也署名在一张合作专辑上(「Ada/Solo 1」按分隔符拆开)。
    static func detailFixture(prefix: String) -> [Song] {
        var songs = catalogFixture(prefix: prefix)
        func add(_ id: String, _ title: String, album: String, artist: String, albumArtist: String, track: Int, year: Int) {
            var song = Song(
                id: "\(prefix)-\(id)", title: title, albumTitle: album, artistName: artist, albumArtistName: albumArtist,
                trackNumber: track, discNumber: 1, duration: 240 + Double(songs.count), fileFormat: .flac,
                filePath: "/Music/\(albumArtist)/\(album)/\(track).flac", sourceID: sourceA, genre: "Pop", year: year
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_000 + Double(songs.count))
            songs.append(song)
        }
        add("live-1", "Blue Live", album: "Ada Live", artist: "Ada", albumArtist: "Ada", track: 1, year: 2005)
        add("live-2", "Room Live", album: "Ada Live", artist: "Ada", albumArtist: "Ada", track: 2, year: 2005)
        add("single-1", "Blue Edit", album: "Blue - Single", artist: "Ada", albumArtist: "Ada", track: 1, year: 2004)
        add("duet-1", "Duet", album: "Duets", artist: "Ada", albumArtist: "Ada/Solo 1", track: 1, year: 2003)
        return songs
    }

    private struct ExpectedArtist {
        let artist: Artist
        let displayName: String
        let releases: [String]
        let appearsOn: [String]
        let categories: [String]
    }

    private func displayName(_ artist: Artist) -> String {
        let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? String(localized: "unknown_artist") : name
    }

    private func categoryPicture(_ albums: [Album], _ categories: (Album) -> Set<AlbumReleaseCategory>) -> [String] {
        albums.map { album in "\(album.id)=" + categories(album).map(\.rawValue).sorted().joined(separator: "+") }
    }

    /// 模型在内存里时艺人页那几句(`ArtistDetailView.albumShelves`、`releases(in:)`)。
    private func expectedArtist(_ artist: Artist, in library: MusicLibrary) -> ExpectedArtist {
        let name = displayName(artist)
        let partition = ArtistAlbumShelfPolicy.partition(
            albums: library.visibleAlbums, artistID: artist.id, displayName: name,
            songAlbumIDs: Set(library.songs(forArtist: artist.id).compactMap(\.albumID)),
            isCredited: { library.isAlbum($0, creditedToArtist: artist.id) }
        )
        return ExpectedArtist(
            artist: artist, displayName: name, releases: partition.releases.map(\.id), appearsOn: partition.appearsOn.map(\.id),
            categories: categoryPicture(partition.releases) { LibraryReleaseCategoryIndex.shared.categories(for: $0, in: library) }
        )
    }

    private func assertCatalogArtist(
        _ expected: ExpectedArtist, in library: MusicLibrary, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let key = try XCTUnwrap(ArtistCatalogShelves.key(
            artistID: expected.artist.id, displayName: expected.displayName, library: library
        ), "\(step): the catalog answers", file: file, line: line)
        let songs = library.songs(forArtist: expected.artist.id)
        let shelves = await ArtistCatalogShelves.load(key, songs: songs, library: library)
        let loaded = try XCTUnwrap(shelves, "\(step): \(expected.artist.name) shelves", file: file, line: line)
        XCTAssertEqual(loaded.release.map(\.id), expected.releases, "\(step): \(expected.artist.name) releases", file: file, line: line)
        XCTAssertEqual(loaded.appearsOn.map(\.id), expected.appearsOn, "\(step): \(expected.artist.name) appears on",
                       file: file, line: line)
        XCTAssertEqual(categoryPicture(loaded.release) { ReleaseCategoryCatalog.categories(for: $0, in: library) },
                       expected.categories, "\(step): \(expected.artist.name) release categories", file: file, line: line)
    }

    private func artists(_ library: MusicLibrary) throws -> [Artist] {
        let ada = try XCTUnwrap(library.visibleArtists.first { $0.name == "Ada" })
        let dj = try XCTUnwrap(library.visibleArtists.first { $0.name == "DJ" })
        let solo = try XCTUnwrap(library.visibleArtists.first { $0.name == "Solo 1" })
        let various = try XCTUnwrap(library.visibleAlbumArtists.first { $0.name == "Various Artists" })
        XCTAssertNil(library.visibleArtist(id: various.id), "only an album artist")
        return [ada, dj, solo, various]
    }

    func testDetailPagesFromTheCatalogEqualTheModel() async throws {
        let (library, _) = try makeLaunchedTwin("detail-pages", songs: Self.detailFixture(prefix: "detail-pages"))
        await assertShadowMatches(library, "fixture")
        let expected = try artists(library).map { expectedArtist($0, in: library) }
        let ada = try XCTUnwrap(expected.first)
        XCTAssertTrue(ada.categories.contains { $0.hasSuffix("=live") }, "the fixture has a live album")
        XCTAssertTrue(ada.categories.contains { $0.hasSuffix("=singleEP") }, "and a single")
        XCTAssertFalse(expected[2].appearsOn.isEmpty || expected[2].releases.isEmpty, "Solo 1 releases and appears on")
        XCTAssertFalse(expected[3].releases.isEmpty, "Various Artists releases")
        // 专辑页:歌、艺人链接、封面借的那首。
        let albums = library.visibleAlbums.filter { ["Duets", "Hits Collection", "Blue Room", "Ada Live"].contains($0.title) }
        XCTAssertEqual(albums.count, 4)
        let albumSongs = albums.map { library.songs(forAlbum: $0.id).map(\.id) }
        let links = albums.map { library.linkedArtists(for: $0).map(\.id) }
        let covers = albums.map { library.preferredArtworkSong(forAlbumID: $0.id)?.id }

        let before = try await releaseForReal(library)
        for artist in expected { try await assertCatalogArtist(artist, in: library, "released") }
        XCTAssertEqual(albums.map { library.songs(forAlbum: $0.id).map(\.id) }, albumSongs, "released: album songs")
        for (album, ids) in zip(albums, links) {
            let linked = await library.linkedArtistsOffTheMain(for: album)
            XCTAssertEqual(linked?.map(\.id), ids, "released: artist links")
        }
        var catalogCovers: [String?] = []
        for album in albums {
            catalogCovers.append(await ArtworkSongCatalogMemo.shared.preferredSong(for: .album(album.id), library: library)?.id)
        }
        XCTAssertEqual(catalogCovers, covers, "released: the song the cover (and the page tint) comes from")
        // 专辑页、艺人页的歌在主线程外读(`CatalogGroupSongs`),与同步读的同一份,不装回模型。
        let pageSongs = CatalogGroupSongs()
        for (album, ids) in zip(albums, albumSongs) {
            await pageSongs.load(.album(album.id), library: library)
            XCTAssertEqual(pageSongs.songs(for: .album(album.id)).map(\.id), ids, "released: \(album.title) page songs")
        }
        for artist in expected {
            await pageSongs.load(.artist(artist.artist.id), library: library)
            XCTAssertEqual(pageSongs.songs(for: .artist(artist.artist.id)).map(\.id), library.artistSongs(artist.artist.id).map(\.id),
                           "released: \(artist.artist.name) page songs")
            XCTAssertEqual(pageSongs.loadedKey, CatalogSongGroup.artist(artist.artist.id).readKey(library: library))
        }
        let batch = await library.albumSongsOffTheMain(albums.map(\.id))
        XCTAssertEqual(albums.map { batch?[$0.id]?.map(\.id) ?? [] }, albumSongs, "released: album songs read in one go")
        assertNoLoadAndNoArrayRead(library, since: before, "released")
    }

    func testArtistShelvesAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let (source, storage) = try await launchFixture("detail-unloaded", songs: Self.detailFixture(prefix: "detail-unloaded"))
        let expected = try artists(source).map { expectedArtist($0, in: source) }
        let library = await launch(try copyOfDirectory(storage, "detail-unloaded-launch"), unloaded: true)
        try await waitUntilUsable(library)
        try await waitUntil("catalog readable") { library.readableCatalogReader != nil }
        let stats = TwinBaseline()
        for artist in expected { try await assertCatalogArtist(artist, in: library, "unloaded launch") }
        assertNoLoadAndNoArrayRead(library, since: stats, "unloaded launch")
    }

    #if os(iOS)
    /// 首页推荐卡的专辑歌在主线程外读好(`loadAlbumSongs`),与同步读的一样;界面编辑的预览只从预览歌里取。
    func testHomeHeroAlbumSongsAreReadOffTheMain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HeroAlbumSongs-\(UUID())")
        let suite = "HeroAlbumSongs-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        library.addSongs((0..<150).map { index in
            Song(id: "hero-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 3)", artistName: "Artist \(index / 3)",
                 trackNumber: 3 - index % 3, duration: 180, fileFormat: .mp3, filePath: "Music/\(index).mp3", sourceID: "hero-fixture")
        }, indexMaintenance: .deferredIncremental)
        await library.waitForPendingIndex()
        let intelligence = MusicIntelligenceService(settingsStore: AISettingsStore(defaults: defaults), recommendationReuseDefaults: defaults)
        let model = HomeHeroRecommendationModel(defaults: defaults)
        await model.refresh(configuration: .init(content: .albums, songCount: 50, albumCount: 6), library: library, intelligence: intelligence)
        let albums = model.albums
        XCTAssertEqual(albums.count, 6)
        XCTAssertTrue(model.songs(ofAlbum: albums[0].id).isEmpty, "not read yet")
        await model.loadAlbumSongs(library: library)
        for album in albums {
            XCTAssertEqual(model.songs(ofAlbum: album.id).map(\.id), library.albumSongs(album.id).map(\.id))
            XCTAssertEqual(model.songs(ofAlbum: album.id).count, 3)
        }
        let preview = Array(model.songs(ofAlbum: albums[0].id).prefix(1))
        XCTAssertEqual(model.songs(ofAlbum: albums[0].id, preview: preview).map(\.id), preview.map(\.id))
        XCTAssertTrue(model.songs(ofAlbum: albums[1].id, preview: preview).isEmpty)
    }

    func testArtistDetailExpandedShelvesShowYearInsteadOfAlbumArtist() async throws {
        let songs = [
            Song(id: "by2-album-1", title: "赛博 2072", albumTitle: "赛博 2072", artistName: "By2",
                 albumArtistName: "By2", trackNumber: 1, duration: 210, fileFormat: .flac,
                 filePath: "/Music/By2/赛博 2072/01.flac", sourceID: Self.sourceA, year: 2023),
            Song(id: "by2-undated-1", title: "Track 1", albumTitle: "未标年专辑", artistName: "By2",
                 albumArtistName: "By2", trackNumber: 1, duration: 200, fileFormat: .flac,
                 filePath: "/Music/By2/未标年专辑/01.flac", sourceID: Self.sourceA, year: nil),
            Song(id: "by2-undated-2", title: "Track 2", albumTitle: "未标年专辑", artistName: "By2",
                 albumArtistName: "By2", trackNumber: 2, duration: 205, fileFormat: .flac,
                 filePath: "/Music/By2/未标年专辑/02.flac", sourceID: Self.sourceA, year: nil),
            Song(id: "by2-single-1", title: "当你望向我", albumTitle: "当你望向我 - Single", artistName: "By2",
                 albumArtistName: "By2", trackNumber: 1, duration: 198, fileFormat: .flac,
                 filePath: "/Music/By2/当你望向我/01.flac", sourceID: Self.sourceA, year: 2026),
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("library"))
        library.addSongs(songs)
        await library.waitForPendingIndex()
        _ = try XCTUnwrap(library.visibleArtists.first { $0.name.caseInsensitiveCompare("By2") == .orderedSame })
        let datedAlbum = try XCTUnwrap(library.visibleAlbums.first { $0.title == "赛博 2072" })
        let undatedAlbum = try XCTUnwrap(library.visibleAlbums.first { $0.title == "未标年专辑" })
        let singleAlbum = try XCTUnwrap(library.visibleAlbums.first { $0.title == "当你望向我 - Single" })

        // 有曲库目录时分类从目录异步读(e41ebc163),第一次问先给默认的「专辑」;等读回来再比,不是同步给出。
        try await waitUntil("single release category read from the catalog") {
            ReleaseCategoryCatalog.categories(for: singleAlbum, in: library).contains(.singleEP)
        }
        let albumCategories = ReleaseCategoryCatalog.categories(for: datedAlbum, in: library)
        let singleCategories = ReleaseCategoryCatalog.categories(for: singleAlbum, in: library)
        XCTAssertTrue(albumCategories.contains(.album))
        XCTAssertTrue(singleCategories.contains(.singleEP))

        let services = AppServices.shared
        let expandedAlbumsImage = try await renderHosted(
            NavigationStack {
                ArtistAlbumsGrid(albums: [datedAlbum, undatedAlbum])
                    .padding(16)
                    .background(Color.white)
            }
            .environment(library)
            .environment(services.playerService)
            .environment(SourceManager(sourcesProvider: { [] })),
            size: CGSize(width: 390, height: 260)
        )
        let expandedAlbumsText = try recognizeText(expandedAlbumsImage)
        XCTAssertTrue(expandedAlbumsText.contains("2023"), "Expected release year 2023, got: \(expandedAlbumsText)")
        XCTAssertTrue(expandedAlbumsText.contains("2"), "Expected song count fallback, got: \(expandedAlbumsText)")
        XCTAssertFalse(expandedAlbumsText.localizedCaseInsensitiveContains("By2"),
                       "Expanded album grid must not render album artist, got: \(expandedAlbumsText)")

        let expandedSinglesImage = try await renderHosted(
            NavigationStack {
                ArtistAlbumsGrid(albums: [singleAlbum])
                    .padding(16)
                    .background(Color.white)
            }
            .environment(library)
            .environment(services.playerService)
            .environment(SourceManager(sourcesProvider: { [] })),
            size: CGSize(width: 390, height: 260)
        )
        let expandedSinglesText = try recognizeText(expandedSinglesImage)
        XCTAssertTrue(expandedSinglesText.contains("2026"), "Expected single/EP year 2026, got: \(expandedSinglesText)")
        XCTAssertFalse(expandedSinglesText.localizedCaseInsensitiveContains("By2"),
                       "Expanded single/EP grid must not render album artist, got: \(expandedSinglesText)")

        let defaultCardImage = try await renderHosted(
            AlbumCardView(album: datedAlbum)
                .frame(width: 140)
                .padding(16)
                .background(Color.white)
                .environment(library)
                .environment(SourceManager(sourcesProvider: { [] })),
            size: CGSize(width: 200, height: 240)
        )
        let defaultCardText = try recognizeText(defaultCardImage)
        XCTAssertTrue(defaultCardText.localizedCaseInsensitiveContains("By2"),
                      "Default AlbumCardView outside artist page must still render album artist, got: \(defaultCardText)")
        XCTAssertFalse(defaultCardText.contains("2023"),
                       "Default AlbumCardView must not replace artist with year, got: \(defaultCardText)")
    }

    func testArtistSelectionEditorCanCancelSaveAndDiscardOnReopen() async throws {
        let song = try XCTUnwrap(Self.fixture().first { $0.artistName == "Ada" })
        let (library, _) = try makeLaunchedTwin("artist-selection", songs: [song])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == "Ada" })
        var draft = ArtistSelectionDraft(artistID: artist.id, artistName: artist.name, playlist: nil, library: library)
        draft.name = "Original"
        draft.toggle(song.id)
        try await library.saveArtistSelection(draft)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let panel = ArtistSelectionsView(artistID: artist.id, artistName: artist.name, library: library) { _ in false }
            .environment(library)
            .environment(SourceManager(sourcesProvider: { [] }))
        let host = UIHostingController(rootView: panel)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }

        func control(_ description: String, matching match: (NSObject) -> Bool) async throws -> NSObject {
            var found: NSObject?
            try await waitUntil(description, timeout: .seconds(4)) {
                window.layoutIfNeeded()
                guard host.presentedViewController?.transitionCoordinator == nil else { return false }
                found = AccessibilityTreeForTests.first(in: window, matching: match)
                return found != nil
            }
            return try XCTUnwrap(found, description)
        }
        func button(_ action: String) async throws -> NSObject {
            try await control(action) {
                $0.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
                    $0.value(forKey: "accessibilityIdentifier") as? String == "artist.selection.\(action)" &&
                    !$0.accessibilityTraits.contains(.notEnabled)
            }
        }
        func tap(_ action: String) async throws {
            let target = try await button(action)
            XCTAssertTrue(target.accessibilityActivate(), action)
        }
        func rename(_ old: String, to name: String) async throws {
            let title = try await control(old) { ($0 as? UITextField)?.text == old }
            let field = try XCTUnwrap(title as? UITextField)
            field.text = name
            field.sendActions(for: .editingChanged)
        }

        try await tap("edit")
        try await tap("cancel")
        try await tap("edit")
        try await rename("Original", to: "Saved")
        try await tap("save")
        try await tap("edit")
        try await rename("Saved", to: "Unsaved")
        try await tap("cancel")
        try await waitUntil("discard confirmation") {
            host.presentedViewController is UIAlertController && host.presentedViewController?.transitionCoordinator == nil
        }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        let discard = try XCTUnwrap(alert.actions.first { $0.style == .destructive })
        // 系统确认框的按钮无法通过 accessibilityActivate 触发，执行它注册的放弃操作。
        let handler = try XCTUnwrap(discard.value(forKey: "handler") as AnyObject?)
        host.dismiss(animated: false)
        typealias Action = @convention(block) (UIAlertAction) -> Void
        unsafeBitCast(handler, to: Action.self)(discard)
        try await tap("edit")
        _ = try await control("reopened saved title") { ($0 as? UITextField)?.text == "Saved" }
        try await tap("cancel")
        _ = try await button("edit")
        XCTAssertEqual(library.artistSelections(for: artist.name).map(\.name), ["Saved"])
        XCTAssertEqual(library.playlistMemberIDs(draft.id), [song.id])
    }

    func testArtistDetailShowsPopularSongsAfterCatalogLoads() async throws {
        let songID = "popular-song-\(UUID().uuidString)"
        let playedSong = Song(
            id: songID, title: "港湾夜行", albumTitle: "潮汐集", artistName: "林岸",
            albumArtistName: "林岸", trackNumber: 1, duration: 210, fileFormat: .flac,
            filePath: "/Music/林岸/潮汐集/01.flac", sourceID: Self.sourceA, year: 2025
        )
        let (library, _) = try makeLaunchedTwin("artist-popular", songs: [playedSong])
        _ = try await releaseForReal(library)
        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == "林岸" })

        let tempStoreDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previousLayout = UserDefaults.standard.object(forKey: ArtistPageSectionLayout.storageKey)
        UserDefaults.standard.removeObject(forKey: ArtistPageSectionLayout.storageKey)
        let previousEntries = PlayHistoryStore.shared.entriesForSync
        PlayHistoryStore.shared.record(song: playedSong, startedAt: Date(), listenedSec: 180)
        defer {
            try? FileManager.default.removeItem(at: tempStoreDir)
            if let previousLayout {
                UserDefaults.standard.set(previousLayout, forKey: ArtistPageSectionLayout.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ArtistPageSectionLayout.storageKey)
            }
            PlayHistoryStore.shared.clearFromRemote()
            if !previousEntries.isEmpty { PlayHistoryStore.shared.mergeRemoteEntries(previousEntries) }
        }

        let services = AppServices.shared
        let image = try await renderHosted(
            NavigationStack {
                ArtistDetailView(artist: artist)
            }
            .environment(library)
            .environment(SourceManager(sourcesProvider: { [] }))
            .environment(SourcesStore(storageDirectoryURL: tempStoreDir))
            .environment(services.playerService)
            .environment(services.metadataBackfill)
            .environment(services.musicIntelligence)
            .environment(services.scraperService)
            .environment(services.scraperSettingsStore)
            .environment(services.playbackSettingsStore)
            .environment(services.themeService)
            .environment(CoverTintProvider())
            .environment(services.batchRemoval),
            size: CGSize(width: 390, height: 1100)
        )
        let text = try recognizeText(image)
        XCTAssertTrue(text.contains("港湾夜行"), "Expected popular song row after async catalog load, got: \(text)")
    }

    /// 流派页在目录还没答出来时:名字和卡片上那两个数先摆着,不说「没有歌曲」;目录能答了自己接着读,歌就出来了;
    /// 读到的是空的才说没有。
    func testGenrePageWaitsForTheCatalogBeforeShowingSongsOrSayingThereAreNone() async throws {
        let songs = (1...5).map { index in
            Song(id: "genre-page-\(index)", title: "纸船夜航 \(index)", albumTitle: "潮汐集", artistName: "林岸", albumArtistName: "林岸",
                 trackNumber: index, duration: 210, fileFormat: .flac, filePath: "/Music/林岸/潮汐集/\(index).flac",
                 sourceID: Self.sourceA, genre: "海港民谣", year: 2025)
        }
        let (library, _) = try makeLaunchedTwin("genre-page", songs: songs)
        _ = try await releaseForReal(library)
        let genre = try XCTUnwrap(library.visibleGenres.first { $0.name == "海港民谣" })
        let catalog = try XCTUnwrap(library.catalogHost)
        let sources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sources) }
        func open(_ genre: LibraryGenre) throws -> UIWindow {
            let services = AppServices.shared
            return try host(
                NavigationStack { GenreDetailView(genre: genre) }
                    .environment(library)
                    .environment(SourceManager(sourcesProvider: { [] }))
                    .environment(SourcesStore(storageDirectoryURL: sources))
                    .environment(services.playerService)
                    .environment(services.metadataBackfill)
                    .environment(services.musicIntelligence)
                    .environment(services.scraperService)
                    .environment(services.scraperSettingsStore)
                    .environment(services.playbackSettingsStore)
                    .environment(services.themeService)
                    .environment(CoverTintProvider())
                    .environment(services.batchRemoval)
                    .environment(\.locale, Locale(identifier: "zh-Hans"))
                    .environment(\.colorScheme, .light)
            )
        }
        func text(in window: UIWindow, until shown: String) async throws -> String {
            let deadline = ContinuousClock.now + .seconds(20)
            while true {
                try await Task.sleep(for: .milliseconds(400))
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let text = try recognizeText(image)
                if text.contains(shown) || ContinuousClock.now >= deadline {
                    add(XCTAttachment(image: image))
                    return text
                }
            }
        }

        // 镜像给不出目录,修订号却说可读:这时的读都答不了。
        catalog.mirror.setReadable(false)
        defer { catalog.mirror.setReadable(true) }
        try await waitUntil("the catalogue stops answering") { !catalog.revisions.isReadable }
        catalog.revisions.setReadable(true)
        let window = try open(genre)
        defer { unhost(window) }
        let waiting = try await text(in: window, until: "海港民谣")
        XCTAssertTrue(waiting.contains("海港民谣"), waiting)
        XCTAssertFalse(waiting.contains("没有歌曲") || waiting.contains("纸船夜航"), waiting)

        catalog.mirror.setReadable(true)
        let loaded = try await text(in: window, until: "纸船夜航")
        XCTAssertTrue(loaded.contains("纸船夜航"), loaded)
        XCTAssertFalse(loaded.contains("没有歌曲"), loaded)

        let empty = try open(LibraryGenre(id: "no-such-genre", name: "空港", songCount: 0, albumCount: 0, representativeSongIDs: []))
        defer { unhost(empty) }
        let nothing = try await text(in: empty, until: "没有歌曲")
        XCTAssertTrue(nothing.contains("没有歌曲"), nothing)
    }

    private func renderHosted<V: View>(_ view: V, size: CGSize) async throws -> UIImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(
            rootView: view
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .environment(\.colorScheme, .light)
        )
        host.safeAreaRegions = []
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = CGRect(origin: .zero, size: size)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
    }

    private func recognizeText(_ image: UIImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined().filter { !$0.isWhitespace }
    }
    #endif
}
