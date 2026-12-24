import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class SearchExperienceTests: XCTestCase {
    func testSearchArtistSuggestionsRankRecentPlaysAndRespectCreditRules() {
        func track(_ name: String?) -> Song {
            Song(id: name ?? "untagged", title: "晚风", artistName: name,
                 fileFormat: .flac, filePath: "/Harbor/1.flac", sourceID: "source")
        }
        let plays = [track("星河 / Aria / ARIA"), track("AC/DC"), track("aria"), track(nil), track("海岸")]
        XCTAssertEqual(SearchSuggestions.frequentArtists(in: plays, configuration: .defaultValue),
                       ["Aria", "星河", "AC/DC", "海岸"])
        let older = Array(repeating: track("旧唱片"), count: 300)
        let window = plays + Array(repeating: track(nil), count: 251)
        XCTAssertEqual(SearchSuggestions.frequentArtists(in: window + older, configuration: .defaultValue),
                       ["Aria", "星河", "AC/DC", "海岸"])
    }

    func testSearchChipsWrapWithoutDroppingWideTermsAndReflowAfterResizing() {
        let terms = ["岸", "风", "一首特别长的歌名", "月光", "大海", "飞鸟"]
        let widths = Dictionary(uniqueKeysWithValues: zip(terms, [CGFloat(44), 44, 490, 60, 60, 60]))
        let narrow = SearchChipRows.rows(terms, widths: widths, available: 96)
        XCTAssertEqual(Array(narrow.prefix(3)), [["岸", "风"], ["一首特别长的歌名"], ["月光"]])
        XCTAssertEqual(narrow.flatMap { $0 }, terms)
        XCTAssertEqual(SearchChipRows.rows(terms, widths: widths, available: 350),
                       [["岸", "风"], ["一首特别长的歌名"], ["月光", "大海", "飞鸟"]])
    }

    func testRecommendationBadgeKeepsAlbumCardHeightAndFitsArtwork() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let manager = SourceManager(sourcesProvider: { [] })
        let album = Album(id: "recommendation", title: "晚风", artistName: "陈试声", songCount: 12)
        for scheme in [ColorScheme.light, .dark] {
            for width in [CGFloat(80), 142] {
                let plain = ImageRenderer(content: AlbumCardView(album: album, showsSongCount: true)
                    .frame(width: width).environment(library).environment(manager)
                    .environment(\.locale, Locale(identifier: "zh-Hans")).environment(\.colorScheme, scheme))
                let recommended = ImageRenderer(content: AlbumCardView(album: album, showsSongCount: true,
                                                                        isIntelligentRecommendation: true)
                    .frame(width: width).environment(library).environment(manager)
                    .environment(\.locale, Locale(identifier: "zh-Hans")).environment(\.colorScheme, scheme))
                XCTAssertEqual(try XCTUnwrap(plain.uiImage).size, try XCTUnwrap(recommended.uiImage).size)
            }
            let content = HStack(alignment: .top, spacing: 20) {
                AlbumCardView(album: album, showsSongCount: true, isIntelligentRecommendation: true)
                    .frame(width: 142)
                VStack(spacing: 10) {
                    Circle().fill(.blue.gradient).frame(width: 112, height: 112)
                        .searchRecommendationOverlay(isRecommended: true, iconOnly: true)
                    Circle().fill(.blue.gradient).frame(width: 44, height: 44)
                        .searchRecommendationOverlay(isRecommended: true, iconOnly: true, inset: 3)
                }
            }
            .padding(20).background(scheme == .dark ? Color.black : .white)
            .environment(library).environment(manager)
            .environment(\.locale, Locale(identifier: "zh-Hans")).environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let attachment = XCTAttachment(image: try XCTUnwrap(renderer.uiImage))
            attachment.name = "search-artwork-recommendations-\(scheme)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testIntelligentBadgeOnlyMarksSupplementsFromTheCurrentQuery() {
        XCTAssertEqual(SearchRecommendationOriginPolicy.intelligentIDs(
            primary: ["literal-album", "overlap"], recommended: ["overlap", "recommended-album", "recommended-album"],
            isCurrentQuery: true
        ), ["recommended-album"])
        XCTAssertTrue(SearchRecommendationOriginPolicy.intelligentIDs(
            primary: ["literal-album"], recommended: ["old-album"], isCurrentQuery: false
        ).isEmpty)
        XCTAssertEqual(SearchRecommendationOriginPolicy.intelligentIDs(
            primary: [SearchCollectionResult.Target.playlist("direct")],
            recommended: [.playlist("direct"), .smartPlaylist("recommended")], isCurrentQuery: true
        ), [.smartPlaylist("recommended")])
    }

    func testAlbumLikeAddsAllCurrentTracksAndPersistsWithoutDuplicatingExistingLikes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let tracks = (1...150).map { index in
            Song(id: "album-track-\(index)", title: "Track \(index)", albumTitle: "Large Album", artistName: "Artist",
                 albumArtistName: "Artist", trackNumber: (index - 1) % 75 + 1, discNumber: (index - 1) / 75 + 1,
                 fileFormat: .flac, filePath: "/Large Album/\(index).flac", sourceID: "source")
        }
        let previousLikes = (1...3).map {
            Song(id: "previous-\($0)", title: "Previous \($0)", albumTitle: "Other Album", artistName: "Other Artist",
                 fileFormat: .mp3, filePath: "/Other Album/\($0).mp3", sourceID: "source")
        }
        library.addSongs([tracks[0]] + previousLikes, affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        let albumID = try XCTUnwrap(library.song(id: tracks[0].id)?.albumID)
        let target = SearchResultActionTarget.album(albumID)
        XCTAssertEqual(target.songs(in: library).map(\.id), [tracks[0].id])
        library.likeSongs(previousLikes.map(\.id) + [tracks[0].id])
        library.addSongs(Array(tracks.dropFirst()), affectedSourceIDs: ["source"], pruneMissingSongs: false)
        await library.waitForPendingIndex()

        var changedLikes: [String] = []
        library.likedStateMutationHandler = { song, previous, desired in
            XCTAssertFalse(previous)
            XCTAssertTrue(desired)
            changedLikes.append(song.id)
        }
        target.addToLiked(in: library)
        let expected = previousLikes.map(\.id) + tracks.map(\.id)
        XCTAssertEqual(library.songs(forPlaylist: MusicLibrary.likedSongsPlaylistID).map(\.id), expected)
        XCTAssertEqual(changedLikes, Array(tracks.dropFirst()).map(\.id))
        target.addToLiked(in: library)
        XCTAssertEqual(changedLikes.count, 149)
        XCTAssertEqual(library.songs(forPlaylist: MusicLibrary.likedSongsPlaylistID).count, 153)

        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Liked album tracks should persist")
        }
        let restored = MusicLibrary(storageDirectory: directory)
        await restored.waitForPendingIndex()
        XCTAssertEqual(restored.songs(forPlaylist: MusicLibrary.likedSongsPlaylistID).map(\.id), expected)
    }

    /// 搜索卡片、专辑页在主线程外读的歌与同步读的那份一样:专辑按碟号曲号,艺人含只当过专辑艺人的那一支。
    func testOffTheMainAlbumAndArtistSongsMatchTheSynchronousRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let tracks = (1...6).map { index in
            Song(id: "t-\(index)", title: "Track \(index)", albumTitle: "Album", artistName: "Singer \(index % 2)",
                 albumArtistName: "Band", trackNumber: 7 - index, discNumber: 1,
                 fileFormat: .flac, filePath: "/Album/\(index).flac", sourceID: "source")
        }
        library.addSongs(tracks, affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        let albumID = try XCTUnwrap(library.song(id: "t-1")?.albumID)

        let album = await library.albumSongsOffTheMain(albumID)
        XCTAssertEqual(album?.map(\.id), ["t-6", "t-5", "t-4", "t-3", "t-2", "t-1"])
        XCTAssertEqual(album?.map(\.id), library.albumSongs(albumID).map(\.id))
        let artistIDs = LibraryCatalogReader.artistIDs(forNames: ["Singer 0", "Singer 1", "Band"])
        for artistID in artistIDs {
            let songs = await library.artistSongsOffTheMain(artistID)
            XCTAssertEqual(songs?.map(\.id), library.artistSongs(artistID).map(\.id))
            XCTAssertFalse(songs?.isEmpty ?? true)
        }

        let detail = CatalogGroupSongs()
        XCTAssertFalse(detail.isLoaded(.album(albumID)))
        await detail.load(.album(albumID), library: library)
        XCTAssertEqual(detail.songs(for: .album(albumID)).map(\.id), album?.map(\.id))
        XCTAssertTrue(detail.songs(for: .album("another-album")).isEmpty)
        XCTAssertEqual(detail.loadedKey, CatalogSongGroup.album(albumID).readKey(library: library))
        let artistID = try XCTUnwrap(artistIDs.first)
        await detail.load(.artist(artistID), library: library)
        XCTAssertEqual(detail.songs(for: .artist(artistID)).map(\.id), library.artistSongs(artistID).map(\.id))
        XCTAssertTrue(detail.songs(for: .album(albumID)).isEmpty, "the page moved to another group")

        let batch = await library.albumSongsOffTheMain([albumID, "missing-album"])
        XCTAssertEqual(batch?[albumID]?.map(\.id), album?.map(\.id))
        XCTAssertEqual(batch?["missing-album"], [])
    }

    func testSingleTrackCollectionsAlwaysAddWhileIndividualSongsCanToggle() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let song = Song(id: "single", title: "Single", albumTitle: "Single Album", artistName: "Single Artist",
                        fileFormat: .mp3, filePath: "/Single/track.mp3", sourceID: "source")
        library.addSongs([song], affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        let current = try XCTUnwrap(library.song(id: song.id))
        let album = SearchResultActionTarget.album(try XCTUnwrap(current.albumID))
        let artist = SearchResultActionTarget.artist(try XCTUnwrap(library.artistIDs(for: current).first))
        let playlist = library.createPlaylist(name: "Single playlist")
        library.add(songID: song.id, toPlaylist: playlist.id)
        let collection = SearchResultActionTarget.collection(
            SearchCollectionResult(target: .playlist(playlist.id), title: playlist.name, detail: "")
        )
        for target in [album, album, artist, collection] {
            target.addToLiked(in: library)
            XCTAssertTrue(library.isLiked(songID: song.id))
            XCTAssertEqual(library.songs(forPlaylist: MusicLibrary.likedSongsPlaylistID).map(\.id), [song.id])
        }
        library.toggleLiked(songID: song.id)
        XCTAssertFalse(library.isLiked(songID: song.id))
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("Collection likes should persist")
        }
    }

    func testIndexRefreshKeepsSemanticRequestAndCompletedPlan() {
        let coordinator = SearchWorkCoordinator()
        XCTAssertTrue(coordinator.beginIntelligence(query: "适合夜晚听的", configurationRevision: 2))
        let semanticTask = Task<Void, Never> {}
        let localTask = Task<Void, Never> {}
        coordinator.intelligenceTask = semanticTask
        coordinator.searchTask = localTask
        let generation = coordinator.intelligenceGeneration
        coordinator.cancelLocalSearch()
        XCTAssertTrue(localTask.isCancelled)
        XCTAssertFalse(semanticTask.isCancelled)
        XCTAssertEqual(coordinator.intelligenceGeneration, generation)
        XCTAssertFalse(coordinator.beginIntelligence(query: "适合夜晚听的", configurationRevision: 2))
        coordinator.intelligencePlan = AISemanticSearchPlan(expandedTerms: ["夜曲"])
        coordinator.intelligenceCompleted = true
        XCTAssertFalse(coordinator.beginIntelligence(query: "适合夜晚听的", configurationRevision: 2))
        XCTAssertTrue(coordinator.intelligenceCompleted)
        XCTAssertEqual(coordinator.intelligencePlan?.expandedTerms, ["夜曲"])
    }

    func testNewQueryOrProviderConfigurationCancelsOldSemanticWork() {
        let coordinator = SearchWorkCoordinator()
        coordinator.beginIntelligence(query: "摇滚", configurationRevision: 1)
        let old = Task<Void, Never> {}
        coordinator.intelligenceTask = old
        coordinator.intelligenceCompleted = true
        coordinator.intelligencePlan = AISemanticSearchPlan(expandedTerms: ["Rock"])
        XCTAssertTrue(coordinator.beginIntelligence(query: "爵士", configurationRevision: 1))
        XCTAssertTrue(old.isCancelled)
        XCTAssertNil(coordinator.intelligencePlan)
        XCTAssertFalse(coordinator.intelligenceCompleted)
        XCTAssertTrue(coordinator.beginIntelligence(query: "爵士", configurationRevision: 2))
    }

    func testPlaylistAndCloudFolderNamesAreSearchedWithoutUsingOpaqueIDs() throws {
        let descriptor = LibraryFolderSourceDescriptor(
            sourceID: "cloud", displayName: "Cloud", scanRoots: ["root-id"], pathSemantics: .opaque,
            providerHierarchy: LibraryFolderProviderHierarchy(
                roots: [.init(path: "root-id", displayName: "Music")],
                items: [
                    .init(path: "folder-id", displayName: "夜间歌单", parentPath: "root-id", isDirectory: true),
                    .init(path: "file-id", displayName: "Track.flac", parentPath: "folder-id", isDirectory: false)
                ]
            )
        )
        let song = Song(id: "track", title: "Track", fileFormat: .flac, filePath: "file-id", sourceID: "cloud")
        let index = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: [song])
        let playlist = Playlist(id: "playlist", name: "夜间歌单精选")
        var deleted = Playlist(id: "deleted", name: "夜间歌单旧版")
        deleted.isDeleted = true
        let results = SearchCatalogTextPolicy.collections(
            query: "夜间歌单", playlists: [playlist, deleted], smartPlaylists: [], folderIndex: index
        )
        XCTAssertEqual(results.count, 2)
        let folder = try XCTUnwrap(results.first { $0.section == .folders })
        XCTAssertEqual(folder.folderSongIDs, ["track"])
        XCTAssertEqual(folder.title, "夜间歌单")
        XCTAssertTrue(folder.detail.contains("Cloud"))
        XCTAssertTrue(SearchCatalogTextPolicy.collections(
            query: "folder-id", playlists: [], smartPlaylists: [], folderIndex: index
        ).isEmpty)
    }

    func testFolderSearchKeepsSourcesDistinctAndIncludesNestedSongs() {
        let sources = ["a", "b"].map {
            LibraryFolderSourceDescriptor(sourceID: $0, displayName: $0, scanRoots: ["/Music"], pathSemantics: .hierarchical)
        }
        let songs = [
            Song(id: "a-track", title: "A", fileFormat: .mp3, filePath: "/Music/歌单/Disc 1/one.mp3", sourceID: "a"),
            Song(id: "b-track", title: "B", fileFormat: .mp3, filePath: "/Music/歌单/two.mp3", sourceID: "b")
        ]
        let index = LibraryFolderIndexBuilder.build(sources: sources, songs: songs)
        let results = SearchCatalogTextPolicy.collections(query: "歌单", playlists: [], smartPlaylists: [], folderIndex: index)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(Set(results.map(\.id)).count, 2)
        XCTAssertEqual(Set(results.flatMap(\.folderSongIDs)), ["a-track", "b-track"])
    }

    func testFolderResultsRankBeforeLoadingMembersAndCheckOnlyAsManySongsAsNeeded() async throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "files", displayName: "Files", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let songs = (0..<2_048).map { i in
            Song(id: "id-\(i)", title: "Sail \(i)", fileFormat: .flac,
                 filePath: "/Music/Coast/Coast \(i)/Song.flac", sourceID: "files")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let playlists = [Playlist(id: "first", name: "Coast"), Playlist(id: "second", name: "Coast"),
                         Playlist(id: "near", name: "A Coast")]
        func matches(_ limit: Int) -> [SearchCollectionResult] {
            SearchCatalogTextPolicy.collections(query: "coast", playlists: playlists, smartPlaylists: [],
                                                folderIndex: index, limit: limit)
        }
        XCTAssertTrue(matches(0).isEmpty)
        let results = matches(6)
        XCTAssertEqual(results.map(\.title), ["Coast", "Coast", "Coast", "A Coast", "Coast 0", "Coast 1"])
        XCTAssertEqual(results.prefix(2).map(\.id), [.playlist("first"), .playlist("second")])
        let folder = try XCTUnwrap(results[2].folder)
        XCTAssertTrue(folder.index === index)
        XCTAssertEqual(folder.count, songs.count)
        var probes = 0
        let status = folder.status(liked: []) { _ in
            probes += 1
            return probes == 2
        }
        XCTAssertEqual(probes, 2)
        XCTAssertTrue(status.canPlay)
        XCTAssertFalse(status.allLiked)
        let resolved = await folder.resolve()
        XCTAssertEqual(resolved, songs.map(\.id))
        let allLiked = folder.status(liked: Set(resolved)) { _ in false }
        XCTAssertTrue(allLiked.allLiked)
        XCTAssertFalse(allLiked.canPlay)
    }

    /// 搜到的歌单那一行:能不能放、是不是都喜欢了看出来就停,看不见的歌不算;整组歌点了才取。
    func testPlaylistResultStopsLookingAsSoonAsItKnowsAndReadsTheSongsOnlyWhenAsked() async throws {
        let songs = (0..<6).map { i in
            Song(id: "row-\(i)", title: "Tide \(i)", artistName: "Harbour Choir", fileFormat: .flac,
                 filePath: "/Tide/\(i).flac", sourceID: "source")
        }
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = songs.map(\.id)
        var reads: [String] = []
        func status(_ ids: [String], liked: Set<String>) -> SearchFolderSelection.Status {
            reads = []
            return SearchFolderSelection.status(of: ids, liked: liked) { reads.append($0); return byID[$0] }
        }
        XCTAssertEqual(status(ids, liked: []), .init(canPlay: true, allLiked: false))
        XCTAssertEqual(reads, ["row-0"])
        XCTAssertEqual(status(ids, liked: Set(ids)), .init(canPlay: true, allLiked: true))
        XCTAssertEqual(reads, ["row-0"])
        XCTAssertEqual(status(["gone"] + ids, liked: Set(ids)), .init(canPlay: true, allLiked: true), "a hidden song does not count")
        XCTAssertEqual(status(ids, liked: Set(ids.dropLast())), .init(canPlay: true, allLiked: false))
        XCTAssertEqual(reads, ["row-0", "row-5"])
        XCTAssertEqual(status([], liked: []), .init(canPlay: false, allLiked: false))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs(songs, affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        let playlist = library.createPlaylist(name: "Low tide", songIDs: Array(ids.reversed()))
        let result = SearchCollectionResult(target: .playlist(playlist.id), title: playlist.name, detail: "")
        let resolved = await library.untilTheCatalogAnswers { await result.resolvedSongIDs(in: library) }
        XCTAssertEqual(resolved, library.songIDs(forPlaylist: playlist.id))
        let read = await library.untilTheCatalogAnswers { await library.everyVisibleSongOffTheMain(ids: Array(ids.reversed()) + ["gone"]) }
        XCTAssertEqual(read?.map(\.id), Array(ids.reversed()))
        for _ in 0..<200 where result.songCount(in: library) != ids.count { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(result.songCount(in: library), ids.count)
    }

    func testFolderBatchResolvesServerItemsInBoundedPagesAndPreservesOrder() throws {
        let ids = (0..<1_025).map { "s-\($0)" }
        let batch = BatchAddToPlaylistSheet.FolderBatch(sourceID: "cloud", ids: ids)
        var pageSizes: [Int] = []
        let prepared = try batch.serverItems(type: .navidrome, restored: ["s-2"]) { page in
            pageSizes.append(page.count)
            return page.map { id in
                Song(id: id, title: "Wave", fileFormat: .flac,
                     filePath: id == "s-800" ? "/unknown" : "/songs/\(id).flac", sourceID: "cloud")
            }
        }
        XCTAssertEqual(prepared.items, ids.filter { $0 != "s-2" && $0 != "s-800" })
        XCTAssertEqual(prepared.skipped, 1)
        XCTAssertEqual(pageSizes.reduce(0, +), ids.count - 1)
        XCTAssertLessThanOrEqual(pageSizes.max() ?? 0, 256)
        XCTAssertThrowsError(try batch.serverItems(type: .navidrome, restored: []) { page in
            page.map { Song(id: $0, title: "Wave", fileFormat: .flac, filePath: "/songs/other.flac", sourceID: "other") }
        })
        XCTAssertThrowsError(try batch.serverItems(type: .navidrome, restored: []) { _ in [] })
    }

    func testCatalogNamesFoldCaseWidthAndAccents() {
        XCTAssertTrue(SearchCatalogTextPolicy.matches("ＣＡＦÉ 晚间精选", query: "cafe"))
        XCTAssertTrue(SearchCatalogTextPolicy.matches("Jazz for a Rainy Night", query: "rainy jazz"))
        XCTAssertFalse(SearchCatalogTextPolicy.matches("Jazz", query: "  "))
    }

    func testHiddenListeningSpacesCannotBeOfferedBySearch() {
        let hidden = LibraryDisplayConfiguration.encodeHiddenSections([.radio, .spokenWord])
        XCTAssertFalse(SearchResultAvailabilityPolicy.isAvailable(.radio, hiddenLibrarySectionsRawValue: hidden))
        XCTAssertFalse(SearchResultAvailabilityPolicy.isAvailable(.spokenWord, hiddenLibrarySectionsRawValue: hidden))
        XCTAssertTrue(SearchResultAvailabilityPolicy.isAvailable(.metadata, hiddenLibrarySectionsRawValue: hidden))
        XCTAssertTrue(SearchResultAvailabilityPolicy.isAvailable(.radio, hiddenLibrarySectionsRawValue: ""))
        let layout = SearchResultLayout(orderRawValue: "", hiddenRawValue: #"["radio"]"#)
        XCTAssertFalse(layout.shows(.radio))
        XCTAssertTrue(layout.shows(.spokenWord))
    }

    func testPlaylistsHoldingTheTopMatchedSongsJoinThePlaylistResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let song = Song(id: "counting", title: "Counting Lanterns", albumTitle: "Paper Coast", artistName: "Harbor Band",
                        fileFormat: .mp3, filePath: "/Paper Coast/counting.mp3", sourceID: "source")
        let other = Song(id: "second", title: "Second Sample", albumTitle: "Daydream Sample", artistName: "Harbor Band",
                         fileFormat: .mp3, filePath: "/Daydream Sample/second.mp3", sourceID: "source")
        library.addSongs([song, other], affectedSourceIDs: ["source"])
        await library.waitForPendingIndex()
        let holding = library.createPlaylist(name: "Road Trip")
        library.add(songID: song.id, toPlaylist: holding.id)
        let unrelated = library.createPlaylist(name: "Quiet")
        library.add(songID: other.id, toPlaylist: unrelated.id)
        let named = library.createPlaylist(name: "Counting Everything")
        library.add(songID: song.id, toPlaylist: named.id)
        let matches = [LibrarySearchResult(song: song, matchKind: .metadata, score: 100, lyricSnippet: nil, lyricTimestamp: nil)]
        let byName = [SearchCollectionResult(target: .playlist(named.id), title: named.name, detail: "")]

        let results = await SearchPlaylistMembershipLookup.results(
            enabled: true, matches: matches, library: library, excluding: byName
        )
        XCTAssertEqual(results.map(\.id), [.playlist(holding.id)], "Only playlists holding the song, not the one already listed by name")
        XCTAssertEqual(results.first?.locatedSongID, song.id)
        XCTAssertEqual(results.first?.section, .playlists)

        let lyricsOnly = [LibrarySearchResult(song: song, matchKind: .lyrics, score: 100, lyricSnippet: "lanterns", lyricTimestamp: nil)]
        let fromLyrics = await SearchPlaylistMembershipLookup.results(enabled: true, matches: lyricsOnly, library: library, excluding: [])
        XCTAssertTrue(fromLyrics.isEmpty, "Only the songs section feeds the playlist lookup")
        let hidden = await SearchPlaylistMembershipLookup.results(enabled: false, matches: matches, library: library, excluding: [])
        XCTAssertTrue(hidden.isEmpty)
    }

    func testPlaybackResolvesCurrentMetadataInsteadOfSearchSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let snapshot = Song(id: "stale", title: "Snapshot", fileFormat: .mp3, filePath: "old-id", sourceID: "cloud", fileSize: 0)
        var current = snapshot
        current.filePath = "current-id"
        current.fileSize = 9_000_000
        library.addSongs([current], affectedSourceIDs: ["cloud"])
        await library.waitForPendingIndex()
        let selected = try XCTUnwrap(SearchPlaybackSelectionPolicy.currentSong(for: snapshot, in: library))
        XCTAssertEqual(selected.fileSize, 9_000_000)
        XCTAssertEqual(selected.filePath, "current-id")
        XCTAssertNil(SearchPlaybackSelectionPolicy.currentSong(
            for: Song(id: "removed", title: "Removed", fileFormat: .mp3, filePath: "42", sourceID: "cloud"), in: library
        ))
    }
}

@MainActor
final class SongListLiveModelTests: XCTestCase {
    private func song(_ id: String) -> Song {
        Song(id: id, title: id, fileFormat: .flac, filePath: id, sourceID: "local")
    }

    func testLongScrollReleasesRowsAndRefreshesOnlyModelsStillOnScreen() throws {
        let cache = SongListCache()
        let kept = song("keep")
        let mounted = try XCTUnwrap(cache.rowModel(id: kept.id, song: kept))
        let mountedPosition = cache.positionModel(at: 0)
        weak var departedRow: SongListRowModel?
        weak var departedPosition: SongListPositionModel?
        for position in 1...12_000 {
            let id = "row-\(position)"
            let model = cache.rowModel(id: id, song: song(id))
            let slot = cache.positionModel(at: position)
            if position == 12_000 { departedRow = model; departedPosition = slot }
        }
        XCTAssertNil(departedRow)
        XCTAssertNil(departedPosition)
        var resolvedIDs: [String] = []
        let snapshot = SongListSnapshotBuilder.build(songs: [kept], order: .title)
        cache.publish(snapshot, pruneRowModels: false) { id in
            resolvedIDs.append(id)
            return id == kept.id ? kept : nil
        }
        XCTAssertEqual(resolvedIDs, [kept.id])
        XCTAssertTrue(cache.rowModel(id: kept.id, song: nil) === mounted)
        XCTAssertTrue(cache.positionModel(at: 0) === mountedPosition)
        XCTAssertEqual(mountedPosition.row?.id, kept.id)
    }

    func testMountedPositionTracksSortRemovalAndReinsertionWhileSongEditsReachItsRow() throws {
        let cache = SongListCache()
        var first = song("a")
        let second = song("b")
        let firstRow = try XCTUnwrap(cache.rowModel(id: first.id, song: first))
        let firstPosition = cache.positionModel(at: 0)
        func publish(_ songs: [Song]) {
            cache.publish(SongListSnapshotBuilder.build(songs: songs, order: .title), pruneRowModels: true) { id in
                songs.first { $0.id == id }
            }
        }
        publish([first, second])
        XCTAssertEqual(firstPosition.row?.id, first.id)
        first.title = "z"
        cache.patch([first.id: first]) { _ in nil }
        XCTAssertEqual(firstRow.song.title, "z")
        publish([first, second])
        XCTAssertEqual(firstPosition.row?.id, second.id)
        publish([])
        XCTAssertNil(firstPosition.row)
        XCTAssertNil(cache.rowModel(id: first.id, song: nil))
        publish([second])
        XCTAssertEqual(firstPosition.row?.id, second.id)
        XCTAssertTrue(cache.positionModel(at: 0) === firstPosition)
    }
}

@MainActor
final class SongListLocationTests: XCTestCase {
    func testVisibleSongHighlightsWithoutScrollingAndCanBeLocatedAgain() throws {
        let location = SongListLocation()
        defer { location.cancel() }
        location.visibilityChanged("current", visible: true)
        location.locate("current")
        let first = try XCTUnwrap(location.request)
        XCTAssertFalse(location.needsScroll)
        XCTAssertEqual(location.highlightedSongID, "current")
        location.locate("current")
        XCTAssertNotEqual(location.request?.id, first.id)
        XCTAssertFalse(location.needsScroll)
        XCTAssertEqual(location.highlightedSongID, "current")
    }

    func testHighlightLifetimeStartsAfterTargetBecomesVisible() async throws {
        let location = SongListLocation(highlightDuration: .milliseconds(80))
        defer { location.cancel() }
        location.locate("far-away")
        let request = try XCTUnwrap(location.request)
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertEqual(location.request?.id, request.id)
        XCTAssertTrue(location.needsScroll)
        XCTAssertNil(location.highlightedSongID)
        location.visibilityChanged("far-away", visible: true)
        XCTAssertEqual(location.highlightedSongID, "far-away")
        XCTAssertFalse(location.needsScroll)
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertNil(location.request)
        XCTAssertNil(location.highlightedSongID)
    }

    func testRepeatedTapRejectsStaleScrollCompletion() throws {
        let location = SongListLocation()
        defer { location.cancel() }
        location.locate("same-song")
        let first = try XCTUnwrap(location.request)
        location.locate("same-song")
        let second = try XCTUnwrap(location.request)
        location.reveal("same-song", requestID: first.id)
        XCTAssertNil(location.highlightedSongID)
        XCTAssertTrue(location.needsScroll)
        location.reveal("same-song", requestID: second.id)
        XCTAssertEqual(location.highlightedSongID, "same-song")
    }

    func testNewTargetSurvivesOldHighlightTimeout() async throws {
        let location = SongListLocation(highlightDuration: .milliseconds(70))
        defer { location.cancel() }
        location.locate("previous")
        location.visibilityChanged("previous", visible: true)
        location.locate("next")
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(location.request?.songID, "next")
        XCTAssertTrue(location.needsScroll)
        XCTAssertNil(location.highlightedSongID)
        location.visibilityChanged("previous", visible: true)
        XCTAssertNil(location.highlightedSongID)
    }

    func testLeavingViewportRequiresAnotherScrollAndCancellationStopsLateReveal() throws {
        let location = SongListLocation()
        location.visibilityChanged("current", visible: true)
        location.locate("current")
        location.visibilityChanged("current", visible: false)
        location.locate("current")
        let pending = try XCTUnwrap(location.request)
        XCTAssertTrue(location.needsScroll)
        location.cancel()
        location.reveal("current", requestID: pending.id)
        XCTAssertNil(location.request)
        XCTAssertNil(location.highlightedSongID)
        XCTAssertFalse(location.needsScroll)
    }

    func testLocationKeepsSourceIdentityForSameNamedSongs() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let first = Song(id: "source-a-song", title: "Same Song", fileFormat: .flac,
                         filePath: "/music/song.flac", sourceID: "source-a")
        let second = Song(id: "source-b-song", title: "Same Song", fileFormat: .flac,
                          filePath: "/music/song.flac", sourceID: "source-b")
        XCTAssertEqual(NowPlayingLibraryActions.locationSongID(for: first, library: library), first.id)
        XCTAssertEqual(NowPlayingLibraryActions.locationSongID(for: second, library: library), second.id)
    }

    /// 行的几何回调在主线程隔离之外读最新视口；被观察的视口照旧等尺寸停下或来了定位请求才跟上。
    func testLatestViewportIsReadableOffTheMainActorAndAdoptedByALocateRequest() async {
        let location = SongListLocation()
        defer { location.cancel() }
        XCTAssertNil(location.latestViewport.withLock { $0 })
        let first = CGRect(x: 0, y: 0, width: 390, height: 700)
        location.setViewport(first)
        XCTAssertTrue(location.hasViewport)
        XCTAssertEqual(location.viewportBounds, first)

        let resized = CGRect(x: 0, y: 0, width: 390, height: 520)
        location.setViewport(resized)
        XCTAssertEqual(location.viewportBounds, first, "without a request the observed viewport waits for the resize to settle")
        let latest = location.latestViewport
        let seenOffMain = await Task.detached { latest.withLock { $0 } }.value
        XCTAssertEqual(seenOffMain, resized)

        location.locate("far-away")
        XCTAssertEqual(location.viewportBounds, resized, "a locate request adopts the latest viewport")
        XCTAssertTrue(location.needsScroll)
    }
}
