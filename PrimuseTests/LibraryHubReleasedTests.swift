import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 6c 单元 4 U3:资料库入口在歌曲模型放掉之后按曲库目录的数和小封面画,与模型在内存里时相同,
/// 不装模型、不读整库数组。
///
/// `musicVideoSongs`、`ambientSongs`、`localPodcastShowCount` 的读不在数组读的诊断里(S8 第 1 项):
/// 这里的证明是放掉之后的答案与装着时相同,读到空的就对不上。
@MainActor
final class LibraryHubReleasedTests: LibraryReleasedTwinTestCase {
    func testLeavingTheLastPreviewStopsTheScanAndAllowsARetry() async {
        let store = LibraryArtworkPreviewSessionStore()
        let began = expectation(description: "开始生成预览")
        let pending = Task {
            await store.selection(for: "library") { _ in
                began.fulfill()
                for _ in 0..<1_000 {
                    if Task.isCancelled { break }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                XCTAssertTrue(Task.isCancelled)
                return LibraryArtworkPreviewSelection(revision: "library", userRevision: "abandoned")
            }
        }
        await fulfillment(of: [began], timeout: 3)
        pending.cancel()
        let stale = await pending.value
        XCTAssertNil(stale)
        XCTAssertNil(store.cachedSelection(for: "library"))
        let fresh = await store.selection(for: "library") { _ in
            LibraryArtworkPreviewSelection(revision: "library", userRevision: "fresh")
        }
        XCTAssertEqual(fresh?.userRevision, "fresh")
        XCTAssertEqual(store.cachedSelection(for: "library")?.userRevision, "fresh")
    }

    /// 放着歌退到后台,曲库每变一次入口就换一次键:都等着,回到前台只有还挂着的那一次去读。
    func testTheHubReadsItsTilesOnlyAfterTheAppReturns() async throws {
        let (library, _) = try makeLaunchedTwin("hub-background", songs: Self.fixture(prefix: "hub-background"))
        await assertShadowMatches(library, "fixture")
        let background = AppBackgroundState(isSet: true)
        let superseded = (0..<5).map { _ in
            Task { await LibraryHubReleased.tileSongs(library: library, background: background) }
        }
        let answered = OSAllocatedUnfairLock(initialState: false)
        let shown = Task {
            let tiles = await LibraryHubReleased.tileSongs(library: library, background: background)
            answered.withLock { $0 = true }
            return tiles
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(answered.withLock { $0 }, "nobody is looking at the hub")
        for task in superseded {
            task.cancel()
            let dropped = await task.value
            XCTAssertNil(dropped, "a key that was replaced meanwhile reads nothing")
        }
        background.set(false)
        let tiles = await shown.value
        XCTAssertEqual(tiles?[.spokenWord]?.isEmpty, false)
    }

    func testLeavingOneWindowKeepsTheOtherWindowsPreview() async {
        let store = LibraryArtworkPreviewSessionStore()
        let began = expectation(description: "开始生成预览")
        let finish = DispatchSemaphore(value: 0)
        let first = Task {
            await store.selection(for: "library") { _ in
                began.fulfill()
                XCTAssertEqual(finish.wait(timeout: .now() + 3), .success)
                return LibraryArtworkPreviewSelection(revision: "library", userRevision: "shared")
            }
        }
        await fulfillment(of: [began], timeout: 3)
        Task { @MainActor in
            first.cancel()
            await Task.yield()
            finish.signal()
        }
        let result = await store.selection(for: "library") { _ in
            XCTFail("重复发起了同一份扫描")
            return LibraryArtworkPreviewSelection()
        }
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(result?.userRevision, "shared")
        XCTAssertEqual(store.cachedSelection(for: "library")?.userRevision, "shared")
    }

    func testTopThreeSkipsUncompetitiveCoverLookupsWithoutLosingLateArtwork() {
        let ids = (0..<128).map { "album-\($0)" }
        let ranked = LibraryArtworkPreviewBuilder.select(ids, maximumCount: ids.count, randomSeed: "covers",
                                                         id: { $0 }, hasArtworkHint: { _ in true })
        var probes = 0
        var firstSeen = false
        let result = LibraryArtworkPreviewBuilder.select(ranked + [ranked[0]], randomSeed: "covers", id: { $0 }) { id in
            probes += 1
            if id != ranked[0] { return true }
            defer { firstSeen = true }
            return firstSeen
        }
        XCTAssertEqual(result, Array(ranked.prefix(3)))
        XCTAssertEqual(probes, 5)
    }

    func testHubPreviewSkipsEquivalentDataAndWritesChangedCovers() async throws {
        let (library, _) = try makeLaunchedTwin("hub-cache", songs: Self.fixture(prefix: "hub-cache"))
        await library.waitForCatalogMirror()
        let current = await library.presentationCacheStamp()
        let stamp = try XCTUnwrap(current)
        let scope = LibraryHubStartupPreview.Scope(sources: [Self.sourceA], artistMode: "all", hidesSingleOnlyAlbumArtists: false)
        let preview = LibraryHubStartupPreview(scope: scope, stamp: stamp, counts: ["songs": 1], chapters: 0,
                                              coverSongIDs: ["songs": ["one"]])
        let data = try XCTUnwrap(preview.encoded())
        let xml = PropertyListEncoder()
        xml.outputFormat = .xml
        XCTAssertNil(preview.encoded(replacing: try xml.encode(preview)), "the same preview need not wake preferences again")
        let changedCover = LibraryHubStartupPreview(scope: scope, stamp: stamp, counts: preview.counts, chapters: 0,
                                                   coverSongIDs: ["songs": ["two"]])
        let updated = try XCTUnwrap(changedCover.encoded(replacing: data))
        XCTAssertEqual(LibraryHubStartupPreview.decode(updated, scope: scope, stamp: stamp), changedCover)
    }

    func testHubCountsAndTilePreviewsAnswerFromTheCatalogWhileReleased() async throws {
        var songs = Self.fixture(prefix: "hub-released")
        songs[0].mvPath = "/Videos/blue-1.mp4"
        songs[4].mvPath = "/Videos/comp-1.mp4"
        let episodes = (1...2).map { index in
            Song(id: "hub-released-episode-\(index)", title: "Episode \(index)", albumTitle: "Daily Show",
                 artistName: "Host", trackNumber: index, duration: 1_800, fileFormat: .mp3,
                 filePath: "/Podcasts/Daily/\(index).mp3", sourceID: Self.sourceA, genre: "Podcast")
        }
        let (library, _) = try makeLaunchedTwin("hub-released", songs: songs, extra: episodes)
        await assertShadowMatches(library, "fixture")
        let tilesLoaded: [LibrarySection: [String]] = [
            .musicVideos: library.musicVideoSongs.prefix(3).map(\.id),
            .spokenWord: library.spokenWordSongs.prefix(3).map(\.id),
            .ambient: library.ambientSongs.prefix(3).map(\.id),
        ]
        XCTAssertFalse(tilesLoaded[.musicVideos]?.isEmpty ?? true)
        XCTAssertFalse(tilesLoaded[.spokenWord]?.isEmpty ?? true)
        let showsLoaded = library.localPodcastShowCount
        XCTAssertGreaterThan(showsLoaded, 0)
        let countsLoaded = [
            library.musicSongs.count, library.visibleSongs.count, library.visibleAlbums.count,
            library.visibleArtists.count, library.visibleGenres.count, library.ambientSongs.count,
            library.musicVideoSongs.count, showsLoaded,
        ]

        let before = try await releaseForReal(library)
        let tiles = await LibraryHubReleased.tileSongs(library: library)
        XCTAssertEqual(tiles?.filter { $0.key != .genres }.mapValues { $0.map(\.id) }, tilesLoaded,
                       "MV, audiobook and ambient tile covers")
        let model = try XCTUnwrap(LibraryHubCatalogCountsModel.shared(for: library))
        for _ in 0..<250 where model.readableCounts == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let counts = try XCTUnwrap(model.readableCounts)
        XCTAssertEqual([
            counts.music, counts.visibleSongCount, counts.albums, counts.artists, counts.genres, counts.ambient,
            counts.musicVideos, counts.podcastShows,
        ], countsLoaded, "the hub's tile counts from the catalog")
        assertNoLoadAndNoArrayRead(library, since: before, "hub while released")
    }

    /// U3b:封面预览(Q2)从曲库目录挑出的与按内存数组挑出的相同(同一个种子;歌、专辑、艺人、备用封面),
    /// 有声书的本数、章数与流派入口的封面也从目录答出与装着时相同的;不装模型、不读整库数组。
    func testHubArtworkSelectionGenreCoversAndBookTotalsMatchTheLoadedLibraryWhileReleased() async throws {
        var songs = Self.fixture(prefix: "hub-selection")
        songs[1].coverArtFileName = "blue-2.jpg"
        songs[5].coverArtFileName = "comp-2.jpg"
        let (library, _) = try makeLaunchedTwin("hub-selection", songs: songs)
        await assertShadowMatches(library, "fixture")
        let pinnedAlbum = try XCTUnwrap(library.visibleAlbums.last?.id)
        let pinnedArtist = try XCTUnwrap(library.visibleArtists.last?.id)
        func picture(_ selection: LibraryArtworkPreviewSelection) -> [String] {
            [selection.songs.map(\.id).joined(separator: ","), selection.albums.map(\.id).joined(separator: ","),
             selection.artists.map(\.id).joined(separator: ",")]
                + selection.albumFallbackSongs.keys.sorted().map { "a:\($0)=\(selection.albumFallbackSongs[$0]!.map(\.id))" }
                + selection.artistFallbackSongs.keys.sorted().map { "r:\($0)=\(selection.artistFallbackSongs[$0]!.map(\.id))" }
        }
        var loadedPictures: [[String]] = []
        for seed in ["seed-a", "seed-b", "seed-c"] {
            loadedPictures.append(picture(LibraryArtworkPreviewBuilder.memorySelection(
                visibleMusic: library.musicSongs, albums: library.visibleAlbums, artists: library.browsableArtists(.allArtists),
                randomSeed: seed, revision: "r", userRevision: "u", playlists: [], playlistMemberIDs: [:], radioStations: [],
                albumOverrideIDs: [], artistOverrideIDs: [], playlistOverrideIDs: [],
                pinnedAlbumIDs: [pinnedAlbum], pinnedArtistIDs: [pinnedArtist]
            )))
        }
        XCTAssertFalse(loadedPictures[0][0].isEmpty)
        let genreCoversLoaded = library.visibleGenres.prefix(3).compactMap { genre in
            genre.representativeSongIDs.lazy.compactMap { library.visibleSong(id: $0) }.first?.id
        }
        let booksLoaded = [library.spokenWordBookCount, library.spokenWordChapterCount]
        XCTAssertGreaterThan(booksLoaded[0], 0)

        let before = try await releaseForReal(library)
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
        for (index, seed) in ["seed-a", "seed-b", "seed-c"].enumerated() {
            let released = try LibraryArtworkPreviewBuilder.catalogSelection(
                catalog: catalog, randomSeed: seed, revision: "r", userRevision: "u", playlists: [], playlistMemberIDs: [:],
                radioStations: [], albumOverrideIDs: [], artistOverrideIDs: [], playlistOverrideIDs: [],
                pinnedAlbumIDs: [pinnedAlbum], pinnedArtistIDs: [pinnedArtist]
            )
            XCTAssertEqual(picture(released), loadedPictures[index], "the same selection for \(seed)")
        }
        let tiles = await LibraryHubReleased.tileSongs(library: library)
        XCTAssertEqual(tiles?[.genres]?.map(\.id), genreCoversLoaded, "genre tile covers")
        let model = try XCTUnwrap(LibraryHubCatalogCountsModel.shared(for: library))
        for _ in 0..<250 where model.readableCounts == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let counts = try XCTUnwrap(model.readableCounts)
        XCTAssertEqual([counts.spokenWordBooks, counts.spokenWordChapters], booksLoaded, "audiobook books and chapters")
        assertNoLoadAndNoArrayRead(library, since: before, "hub selection while released")
    }

    private func previewTrack(_ id: String, source: String, cover: String? = nil, genre: String? = nil) -> Song {
        var song = Song(id: id, title: id, albumTitle: "Shared Title", artistName: "Shared Name",
                        duration: 120, fileFormat: .mp3, filePath: "/Media/\(id).mp3",
                        sourceID: source, genre: genre, coverArtFileName: cover)
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: "Unknown")
        return song
    }

    func testMusicPreviewsNeverFillEmptySlotsWithChaptersEvenWhenAPlaylistUsesTheirCovers() throws {
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("hub.sqlite").path)
        defer { catalog.close() }
        let rules = SpokenWordFolderRules(folders: [:], sources: [], declaredSpokenWordSourceIDs: ["books"])
        var classification = SpokenWordClassificationInputs(
            overrides: ["episode": .podcast, "rain": .ambient], folderRules: rules, collectionOnlySongIDs: ["private"]
        )
        try catalog.setGroupingConfiguration(.init(classification: classification))
        let chapters = (1...4).map { previewTrack("chapter-\($0)", source: "books", cover: "book-\($0).jpg") }
        _ = try catalog.apply(upserts: chapters)
        let playlists = (1...4).map { Playlist(id: "mix-\($0)", name: "Mix \($0)") }
        func select(_ members: [String: [String]] = [:]) throws -> LibraryArtworkPreviewSelection {
            try LibraryArtworkPreviewBuilder.catalogSelection(
                catalog: catalog, randomSeed: "hub", revision: "r", userRevision: "u",
                playlists: playlists, playlistMemberIDs: members, radioStations: [],
                albumOverrideIDs: [], artistOverrideIDs: [], playlistOverrideIDs: [],
                pinnedAlbumIDs: [], pinnedArtistIDs: []
            )
        }
        XCTAssertTrue(try select().songs.isEmpty)
        let first = previewTrack("song-1", source: "music")
        let second = previewTrack("song-2", source: "music")
        let excluded = ["episode", "rain", "private"].map { previewTrack($0, source: "music", cover: "\($0).jpg") }
        _ = try catalog.apply(upserts: excluded + [first, second, previewTrack("off", source: "disabled", cover: "off.jpg")])
        try catalog.setSourceEnabled(false, sourceID: "disabled")
        let plain = try select()
        let missing = try XCTUnwrap(playlists.first { item in !plain.playlists.contains { $0.id == item.id } })
        let mixed = try select([missing.id: [chapters[0].id]])
        XCTAssertEqual(mixed.playlists.first?.id, missing.id, "A chapter is still a cover hint for its own playlist")
        let albumID = try XCTUnwrap(first.albumID)
        let artistID = try XCTUnwrap(first.artistID)
        for selection in [plain, mixed] {
            let expected = [first.id, second.id]
            XCTAssertEqual(selection.songs.map(\.id).sorted(), expected)
            XCTAssertEqual(selection.albumFallbackSongs[albumID]?.map(\.id).sorted(), expected)
            XCTAssertEqual(selection.artistFallbackSongs[artistID]?.map(\.id).sorted(), expected)
        }
        classification.overrides[first.id] = .spokenWord
        try catalog.setGroupingConfiguration(.init(classification: classification))
        XCTAssertEqual(try select().songs.map(\.id), [second.id])
    }

    func testRestoredMusicCoversRespectReclassificationWithoutChangingBookOrPlaylistCovers() {
        let song = previewTrack("music", source: "mixed")
        let chapter = previewTrack("now-a-book", source: "mixed")
        let hidden = previewTrack("playlist-only", source: "mixed")
        let classification = SpokenWordClassificationInputs(
            overrides: [chapter.id: .spokenWord], collectionOnlySongIDs: [hidden.id]
        )
        let cached = [chapter, hidden, song]
        for section in [LibrarySection.songs, .recommendations, .albums, .artists, .genres] {
            XCTAssertEqual(section.previewSongs(cached, classification: classification).map(\.id), [song.id])
        }
        for section in [LibrarySection.spokenWord, .playlists] {
            XCTAssertEqual(section.previewSongs(cached, classification: classification).map(\.id), cached.map(\.id))
        }
    }

    func testBookCannotCoverMusicPreviewThroughSharedAlbumOrArtistTile() async throws {
        let song = previewTrack("music-tile", source: Self.sourceA)
        let book = previewTrack("book-tile", source: Self.sourceA, cover: "chapter.jpg", genre: "Audiobook")
        let (library, _) = try makeLaunchedTwin("shared-tile", songs: [song, book])
        await assertShadowMatches(library, "shared-tile")
        let albumID = try XCTUnwrap(song.albumID)
        let artistID = try XCTUnwrap(song.artistID)
        let memo = ArtworkSongCatalogMemo()
        let failures = ArtworkFallbackAttempts()
        let identity: (Song) -> String = { $0.id }
        for owner in [ArtworkSongCatalogMemo.Owner.album(albumID), .artist(artistID)] {
            let state = ArtworkTileSongs()
            let question = state.question(for: owner, failures: failures, library: library, identity: identity)
            let answer = await memo.tileSongs(answering: question, keeping: state, library: library)
            let tile = try XCTUnwrap(answer)
            XCTAssertEqual(tile.song(for: owner, failures: failures, library: library, identity: identity)?.id, book.id)
            XCTAssertNil(tile.song(for: owner, failures: failures, library: library, musicOnly: true, identity: identity))
        }
    }
}
