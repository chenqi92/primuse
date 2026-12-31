import CloudKit
import Foundation
import Observation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LibraryCatalogDualWriteTests: LibraryReleasedTwinTestCase {

    // MARK: - Authoritative writes & browse queries per entry point

    func testAddReplaceAndAssetEditsAreMirrored() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")
        XCTAssertNotNil(library.catalogHost?.mirror.readableCatalog)

        songs[0].title = "Blue One (Remaster)"
        library.replaceSong(songs[0])
        await assertShadowMatches(library, "replaceSong")

        songs[5].albumTitle = "Mixtape Deluxe"
        songs[6].albumTitle = "Mixtape Deluxe"
        library.replaceSongs([songs[5], songs[6]])
        await assertShadowMatches(library, "replaceSongs")

        library.updateLyricsText([songs[1].id: "la la la"])
        library.updateAssetReferences(songID: songs[2].id, coverRef: "blue-alt.jpg")
        library.updateMusicVideoReference(songID: songs[3].id, mvPath: "/Videos/blue.mp4")
        await assertShadowMatches(library, "lyrics/asset/MV references")
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
        XCTAssertEqual(try catalog.song(id: songs[1].id)?.lyricsText, "la la la")
        XCTAssertEqual(try catalog.song(id: songs[2].id)?.coverArtFileName, "blue-alt.jpg")
    }

    func testMutationsReachTheCatalogWhileBackgroundMaintenanceIsHeld() async throws {
        let held = InteractionFlag()
        let library = makeLibrary(maintenanceAllowed: { !held.isSet })
        var songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")

        held.set()
        try await Task.sleep(for: .milliseconds(600))
        songs[0].title = "Edited While Held"
        library.replaceSong(songs[0])
        let fresh = Song(id: "held-fresh", title: "Added While Held", albumTitle: "Held", artistName: "Held Artist",
                         fileFormat: .flac, filePath: "/Music/Held/01 Added.flac", sourceID: Self.sourceA)
        library.addSongs([fresh], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var caughtUp = false
        while ContinuousClock.now < deadline {
            if try catalog.song(id: songs[0].id)?.title == "Edited While Held", try catalog.song(id: fresh.id) != nil {
                caughtUp = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(caughtUp, "incremental writes must not wait for the background-maintenance gate")
        held.set(false)
        await assertShadowMatches(library, "after the held writes")
    }

    func testAlbumGridCatalogMatchesTheInMemoryOrderAndFilters() async throws {
        let library = makeLibrary()
        library.addSongs(Self.fixture(), affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let unknown = String(localized: "unknown_artist")
        let year = Calendar.current.component(.year, from: Date())
        // 同一个文件夹里每首歌艺人都不同的专辑(「Mixtape」)现在归成一张合辑,不再按艺人拆成几张。
        XCTAssertGreaterThanOrEqual(library.visibleAlbums.count, 3)
        for order in [LibraryAlbumBrowseOrder.artist, .title, .year] {
            for (query, hidesSingles) in [("", false), ("", true), ("o", false), ("zzz-no-match", false)] {
                let predicate = AlbumGridAlbumPredicate(
                    query: query, likedOnly: false, hidesSingleSongAlbums: hidesSingles,
                    favorites: LibraryFavoriteLedger(), unknownArtistName: unknown
                )
                let layout = LibraryAlbumBrowseLayoutBuilder.layout(
                    albums: library.visibleAlbums, order: order, unknownArtistName: unknown, currentYear: year
                )
                var kept: [Int] = []
                for (offset, album) in layout.items.enumerated() where predicate.matches(album) { kept.append(offset) }
                let expected = kept.map { layout.items[$0].id }
                let model = LibraryListModel(
                    query: LibraryAlbumBrowseQuery(
                        order: order, unknownArtistName: unknown, currentYear: year,
                        predicate: predicate.isEmpty ? nil : predicate
                    ),
                    reader: host.reader, revisions: host.revisions
                )
                await model.reload()
                var actual: [String] = []
                for index in 0..<model.count {
                    if let album = await model.waitForItem(at: index) { actual.append(album.id) }
                }
                let context = "order=\(order) query=\(query) hidesSingles=\(hidesSingles)"
                XCTAssertEqual(actual, expected, context)
                XCTAssertEqual(model.browseSections, LibraryBrowseLayout<Album>.sections(layout.sections, keeping: kept), context)
            }
        }
    }

    func testArtistBrowseCatalogMatchesTheInMemoryOrderAndSearch() async throws {
        let library = makeLibrary()
        library.addSongs(Self.fixture(), affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let unknown = String(localized: "unknown_artist")
        let layout = LibraryArtistBrowseLayoutBuilder.layout(artists: library.visibleArtists, unknownArtistName: unknown)
        XCTAssertGreaterThan(layout.items.count, 2)
        for search in ["", "a", "zzz-no-match"] {
            var kept: [Int] = []
            for (offset, artist) in layout.items.enumerated()
            where search.isEmpty || artist.name.localizedCaseInsensitiveContains(search) { kept.append(offset) }
            let model = LibraryListModel(
                query: LibraryArtistBrowseQuery(unknownArtistName: unknown, search: search),
                reader: host.reader, revisions: host.revisions
            )
            await model.reload()
            var actual: [String] = []
            for index in 0..<model.count {
                if let artist = await model.waitForItem(at: index) { actual.append(artist.id) }
            }
            XCTAssertEqual(actual, kept.map { layout.items[$0].id }, "search=\(search)")
            XCTAssertEqual(model.browseSections, LibraryBrowseLayout<Artist>.sections(layout.sections, keeping: kept), "search=\(search)")
        }
    }

    func testGenrePageCatalogMatchesTheInMemoryGenres() async throws {
        let library = makeLibrary()
        library.addSongs(Self.fixture(), affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let list = GenreCatalogList()
        list.activate(host: try XCTUnwrap(library.catalogHost))
        for _ in 0..<200 where list.readableGenres == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(library.visibleGenres.isEmpty)
        XCTAssertEqual(list.readableGenres, library.visibleGenres)
        list.deactivate()
    }

    func testDeletesLocalRemovalsAndRestoresAreMirrored() async throws {
        let library = makeLibrary()
        let songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")

        _ = library.deleteSongs([songs[4]])
        await assertShadowMatches(library, "deleteSongs")
        XCTAssertNil(library.song(id: songs[4].id))

        let removed = try library.removeSongsFromThisDevice([songs[7], songs[8]])
        XCTAssertFalse(removed.isEmpty)
        await assertShadowMatches(library, "removeSongsFromThisDevice")
        XCTAssertNil(library.song(id: songs[7].id))

        _ = try library.restoreSongsRemovedFromThisDevice([songs[7].id])
        await assertShadowMatches(library, "restoreSongsRemovedFromThisDevice")
        XCTAssertNotNil(library.song(id: songs[7].id))

        library.restoreDeletedSong(songs[4])
        await assertShadowMatches(library, "restoreDeletedSong")
    }

    func testRemapAndSourceRemovalAreMirrored() async throws {
        let library = makeLibrary()
        let songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")

        library.remapSongIDs([songs[0].id: songs[0].id + "-v2", songs[9].id: songs[9].id + "-v2"])
        await assertShadowMatches(library, "remapSongIDs")
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
        XCTAssertNil(try catalog.song(id: songs[0].id))
        XCTAssertNotNil(try catalog.song(id: songs[0].id + "-v2"))

        await library.removeSongsForSource(Self.sourceB)
        await assertShadowMatches(library, "removeSongsForSource")
        XCTAssertEqual(try XCTUnwrap(library.catalogHost?.mirror.readableCatalog).songCountsBySource(.everything)[Self.sourceB], nil)
    }

    func testConfigurationChangesReachTheCatalog() async throws {
        let library = makeLibrary()
        let songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")

        library.updateDisabledSourceIDs([Self.sourceB])
        await assertShadowMatches(library, "disable source")
        library.updateDisabledSourceIDs([])
        await assertShadowMatches(library, "enable source")

        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        let before = mirror.statistics
        var configuration = ArtistNameConfiguration.defaultValue
        configuration.separators = configuration.separators.filter { $0 != "、" }
        configuration.mergesCollaborativeAlbums.toggle()
        library.updateArtistNameConfiguration(configuration)
        await assertShadowMatches(library, "artist-name configuration")
        XCTAssertGreaterThan(mirror.statistics.frozenReads, before.frozenReads)
        XCTAssertEqual(mirror.statistics.unreadableSpells, before.unreadableSpells)
        XCTAssertFalse(mirror.readsAreFrozen)
        XCTAssertEqual(mirror.readableCatalog?.isFrozenView, false)

        let separatorsKey = GenreSplitPreference.storageKey
        let previousSeparators = UserDefaults.standard.object(forKey: separatorsKey)
        defer {
            if let previousSeparators {
                UserDefaults.standard.set(previousSeparators, forKey: separatorsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: separatorsKey)
            }
            GenreSplitPreference.refresh()
        }
        UserDefaults.standard.set(GenreSeparatorOptions([.slash, .comma]).rawValue, forKey: separatorsKey)
        GenreSplitPreference.refresh()
        library.genreSeparatorsDidChange()
        await assertShadowMatches(library, "genre separators")

        SpokenWordStore.shared.setKind(.spokenWord, forSongIDs: [songs[5].id])
        defer { SpokenWordStore.shared.setKind(nil, forSongIDs: [songs[5].id]) }
        library.refreshContentClassification()
        await assertShadowMatches(library, "classification change")
    }

    // MARK: - Reader façade, list models & overlay consistency

    func testReaderAnswersMatchTheInMemoryLibrary() async throws {
        let library = makeLibrary()
        let songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let reader = try XCTUnwrap(library.catalogHost?.reader)

        let ids = [songs[3].id, songs[0].id, "missing"]
        let byID = try await reader.songs(ids: ids)
        XCTAssertEqual(byID.map(\.id), ids.compactMap { library.song(id: $0)?.id })

        let chapterKind = try await reader.contentKind(songID: songs[10].id)
        XCTAssertEqual(chapterKind, .spokenWord)
        let ambientRows = try await reader.rowList(kinds: [.ambient])
        XCTAssertEqual(ambientRows.count, library.ambientSongs.count)

        let counts = try await reader.counts()
        XCTAssertEqual(counts.visibleSongCount, library.visibleSongs.count)
        XCTAssertEqual(counts.music, library.musicSongs.count)
        XCTAssertEqual(counts.spokenWord, library.spokenWordSongs.count + library.localPodcastSongs.count)
        XCTAssertEqual(counts.podcast, library.localPodcastSongs.count)
        XCTAssertEqual(counts.albums, library.visibleAlbums.count)
        XCTAssertEqual(counts.artists, library.visibleArtists.count)
        XCTAssertEqual(counts.genres, library.visibleGenres.count)
        XCTAssertTrue(counts.hasPlayableMusic)
        let mvRows = try await reader.musicVideoRowList()
        XCTAssertEqual(mvRows.count, library.musicVideoSongs.count)

        let sourceRows = try await reader.rowList(sourceID: Self.sourceB)
        let sourceSongs = try await reader.songs(rowids: Array(sourceRows.rowids)).compactMap { $0 }
        XCTAssertEqual(sourceSongs.map(\.id), library.sourceVisibleSongs(Self.sourceB).map(\.id))
        let hasSongs = try await reader.containsSongs(sourceID: Self.sourceB)
        XCTAssertTrue(hasSongs)
        let excluded = try await reader.songs(sourceID: Self.sourceA, excluding: [songs[0].id], limit: 3)
        XCTAssertEqual(
            excluded.map(\.id),
            Array(library.sourceVisibleSongs(Self.sourceA).map(\.id).filter { $0 != songs[0].id }.prefix(3))
        )
        let byPath = try await reader.songIDs(sourceID: Self.sourceA, keys: [songs[1].filePath]) { $0.filePath }
        XCTAssertEqual(byPath[songs[1].filePath], songs[1].id)

        let exact = try await reader.songID(sourceID: Self.sourceA, filePath: songs[2].filePath)
        XCTAssertEqual(exact, songs[2].id)
        let cueRows = try await reader.rowList(sourceID: Self.sourceA, filePath: "/Music/Live/set.flac")
        XCTAssertEqual(cueRows.count, 2)
        let folderRows = try await reader.rowList(sourceID: Self.sourceA, directory: "/Music/Ada/Blue Room", recursive: false)
        XCTAssertEqual(folderRows.count, 4)
        let recursiveRows = try await reader.rowList(sourceID: Self.sourceA, directory: "/Music", recursive: true)
        XCTAssertEqual(recursiveRows.count, songs.filter { $0.sourceID == Self.sourceA && $0.filePath.hasPrefix("/Music/") }.count)
        let stems = try await reader.fileStems(sourceID: Self.sourceA, directory: "/Music/Mixtape")
        XCTAssertEqual(stems, ["1", "2", "3"])

        let album = try XCTUnwrap(library.visibleAlbums.first { $0.title == "Mixtape" })
        let albumSongs = try await reader.albumSongs(albumID: album.id)
        XCTAssertEqual(albumSongs.map(\.id), library.songs(forAlbum: album.id).map(\.id))
        let grouped = try await reader.albumSongIDs(albumIDs: [album.id])
        XCTAssertEqual(grouped[album.id], library.songs(forAlbum: album.id).map(\.id))
        let albumHasSongs = try await reader.albumHasSongs(albumID: album.id)
        XCTAssertTrue(albumHasSongs)

        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == "Ada" })
        let artistRows = try await reader.artistSongRowList(artistID: artist.id)
        let artistSongs = try await reader.songs(rowids: Array(artistRows.rowids)).compactMap { $0 }
        XCTAssertEqual(artistSongs.map(\.id), library.songs(forArtist: artist.id).map(\.id))
        let byName = try await reader.artistSongRowList(names: ["Ben"])
        let byNameSongs = try await reader.songs(rowids: Array(byName.rowids)).compactMap { $0 }
        XCTAssertEqual(byNameSongs.map(\.id), library.trackSongIDs(forArtistNamed: "Ben"))

        let genres = try await reader.genres()
        XCTAssertEqual(genres.map(\.id), library.visibleGenres.map(\.id))
        if let genre = library.visibleGenres.first {
            let genreRows = try await reader.genreSongRowList(genreID: genre.id)
            let genreSongs = try await reader.songs(rowids: Array(genreRows.rowids)).compactMap { $0 }
            XCTAssertEqual(Set(genreSongs.map(\.id)), Set(library.songs(forGenre: genre.id).map(\.id)))
        }

        let shelf = try await reader.bookshelf(kind: .spokenWord)
        let groupedBooks = SpokenWordBookGrouping.books(from: library.spokenWordSongs.map { SpokenWordBookItem(song: $0) })
        XCTAssertEqual(shelf.count, groupedBooks.count)

        let firstK = try await reader.firstSongs(.visibleMusic, limit: 4)
        XCTAssertEqual(firstK.map(\.id), Array(library.musicSongs.prefix(4).map(\.id)))
        let randomA = try await reader.randomSongs(.visibleMusic, count: 4, seed: 7)
        let randomB = try await reader.randomSongs(.visibleMusic, count: 4, seed: 7)
        XCTAssertEqual(randomA.map(\.id), randomB.map(\.id))

        let recent = try await reader.recentlyAddedSongs(limit: 3)
        let expectedRecent = library.musicSongs.sorted { $0.dateAdded > $1.dateAdded }.prefix(3).map(\.id)
        XCTAssertEqual(recent.map(\.id), Array(expectedRecent))

        let found = try await reader.searchSongs("blue b", limit: 10)
        XCTAssertEqual(Set(found.map(\.id)), Set(songs.filter { $0.title.lowercased().contains("blue b") }.map(\.id)))
        let foundAlbums = try await reader.searchAlbums("mixtape", limit: 5)
        XCTAssertEqual(Set(foundAlbums.map(\.id)), Set(library.searchAlbums(query: "mixtape", limit: 5).map(\.id)))
        let foundArtists = try await reader.searchArtists("narr", limit: 5)
        XCTAssertTrue(foundArtists.isEmpty)

        let matches = try await reader.matchExternal([
            .init(title: "Comp 2", artists: ["Artist 2"], duration: songs[5].duration),
            .init(title: "Nonexistent", artists: ["Nobody"], duration: nil),
        ])
        XCTAssertEqual(matches, [songs[5].id, nil])

        let children = try await reader.folderChildren(sourceID: Self.sourceA, path: "/Music")
        XCTAssertEqual(Set(children.map(\.name)), ["Ada", "Mixtape", "Loose", "Live"])
        let folderSongs = try await reader.folderSongRowList(sourceID: Self.sourceA, path: "/Music/Mixtape")
        XCTAssertEqual(folderSongs.count, 3)

        let mp3s = try await reader.rowList(matching: LibraryMaintenancePredicate(formats: [.mp3]))
        XCTAssertEqual(mp3s.count, library.songs.filter { $0.fileFormat == .mp3 }.count)
        let duration = try await reader.totalDuration()
        XCTAssertEqual(duration, library.musicSongs.reduce(0) { $0 + $1.duration }, accuracy: 0.001)
    }

    func testListModelFollowsLibraryMutations() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        let model = host.songList(.sorted(.title, .visibleMusic))
        model.activate()
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.count, library.musicSongs.count)

        songs[5].title = "AAA first by title"
        library.replaceSong(songs[5])
        await library.waitForCatalogMirror()
        var first: Song?
        while ContinuousClock.now < deadline + .seconds(5) {
            first = await model.waitForItem(at: 0)
            if first?.id == songs[5].id { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(first?.title, "AAA first by title")
    }

    func testCatalogReadsByIDMatchWhileWritesAreInFlight() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        XCTAssertEqual(host.pendingWrites.pendingCount, 0)
        var ids = Set(songs.map(\.id))

        func assertReadsMatch(_ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let lookup = try XCTUnwrap(host.songLookup(), "\(step): catalog cannot answer", file: file, line: line)
            for id in ids.sorted() {
                XCTAssertEqual(try lookup.song(id: id), library.storedSong(id: id), "\(step): \(id)", file: file, line: line)
            }
        }

        func assertReadsMatchUntilCaughtUp(_ step: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            try assertReadsMatch(step, file: file, line: line)
            await library.waitForCatalogMirror()
            try assertReadsMatch("\(step) (caught up)", file: file, line: line)
            XCTAssertEqual(host.pendingWrites.pendingCount, 0, "\(step): left in overlay", file: file, line: line)
        }

        songs[0].title = "Blue One (Remaster)"
        library.replaceSong(songs[0])
        try await assertReadsMatchUntilCaughtUp("replaceSong")

        songs[5].albumTitle = "Mixtape Deluxe"
        songs[6].albumTitle = "Mixtape Deluxe"
        library.replaceSongs([songs[5], songs[6]])
        try await assertReadsMatchUntilCaughtUp("replaceSongs")

        library.updateLyricsText([songs[1].id: "la la la"])
        try await assertReadsMatchUntilCaughtUp("updateLyricsText")

        library.updateAssetReferences(songID: songs[2].id, coverRef: "blue-alt.jpg")
        library.updateMusicVideoReference(songID: songs[3].id, mvPath: "/Videos/blue.mp4")
        library.flushPendingAssetReferencePatches()
        try await assertReadsMatchUntilCaughtUp("asset references")

        _ = library.deleteSongs([songs[4]])
        try await assertReadsMatchUntilCaughtUp("deleteSongs")

        XCTAssertFalse(try library.removeSongsFromThisDevice([songs[7], songs[8]]).isEmpty)
        try await assertReadsMatchUntilCaughtUp("removeSongsFromThisDevice")
        _ = try library.restoreSongsRemovedFromThisDevice([songs[7].id])
        try await assertReadsMatchUntilCaughtUp("restoreSongsRemovedFromThisDevice")

        let renamed = [songs[0].id: songs[0].id + "-v2", songs[9].id: songs[9].id + "-v2"]
        ids.formUnion(renamed.values)
        library.remapSongIDs(renamed)
        try await assertReadsMatchUntilCaughtUp("remapSongIDs")

        let fresh = Song(id: "pending-fresh", title: "Fresh", albumTitle: "New", artistName: "Ada", duration: 200,
                         fileFormat: .flac, filePath: "/Music/New/fresh.flac", sourceID: Self.sourceA)
        ids.insert(fresh.id)
        library.addSongs([fresh], affectedSourceIDs: [Self.sourceA])
        try await assertReadsMatchUntilCaughtUp("addSongs")

        await library.removeSongsForSource(Self.sourceB)
        try await assertReadsMatchUntilCaughtUp("removeSongsForSource")
        XCTAssertNil(library.storedSong(id: songs[7].id))
    }

    func testDuplicateCopiesFromTheCaughtUpCatalogMatchTheWholeLibrary() async throws {
        let library = makeLibrary(disabledSourceIDs: [Self.sourceB])
        var songs: [Song] = []
        for index in 0..<30 {
            let title = ["Blue", "blue ", "Écho", "Echo", "Rain"][index % 5]
            songs.append(Song(
                id: "dup-\(index)", title: title, albumTitle: "Album \(index % 3)",
                artistName: index % 4 == 0 ? nil : ["Ada", "ADA", "Ben"][index % 3],
                albumArtistName: index % 4 == 0 ? "Ada" : nil,
                duration: Double(200 + index % 3), fileFormat: index % 2 == 0 ? .flac : .mp3,
                filePath: "/Music/dup/\(index).flac", sourceID: index % 3 == 0 ? Self.sourceB : Self.sourceA
            ))
        }
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "duplicate fixture")
        var edited = songs[7]
        edited.title = "Rain"
        library.replaceSong(edited)

        let caughtUp = await library.catalogReaderCaughtUp()
        let reader = try XCTUnwrap(caughtUp)
        for song in library.songs {
            let fromCatalog = try await reader.read { catalog in
                try DuplicateDetector.copies(of: song) { body in
                    try catalog.forEachSong(.everything) { _, candidate in
                        try body(candidate)
                        return true
                    }
                }
            }
            XCTAssertEqual(fromCatalog.map(\.id), DuplicateDetector.copies(of: song, in: library.songs).map(\.id), song.id)
        }
        let groups = try await DuplicateCatalogScan.detect(reader: reader, scope: .everything)
        let expected = DuplicateDetector.detect(in: library.songs)
        func membership(_ groups: [DuplicateGroup]) -> [[String]] {
            groups.map { $0.songs.map(\.id) }.sorted { $0.joined(separator: ",") < $1.joined(separator: ",") }
        }
        XCTAssertEqual(membership(groups), membership(expected))
        XCTAssertFalse(expected.isEmpty)
    }

    func testSiriNamedItemsFromTheCatalogMatchTheInMemoryLists() async throws {
        let library = makeLibrary(disabledSourceIDs: [Self.sourceB])
        library.addSongs(Self.fixture(), affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        XCTAssertEqual(library.catalogHost?.revisions.isReadable, true)

        func summary(_ items: [SiriNamedMediaItem]) -> [String] {
            items.map { "\($0.id)|\($0.name)|\($0.aliases)" }
        }
        func memoryAlbums(_ artist: String?) -> [SiriNamedMediaItem] {
            library.visibleAlbums.compactMap { album in
                if let artist, !artist.isEmpty, album.artistName?.localizedCaseInsensitiveContains(artist) != true { return nil }
                let name = album.artistName.map { $0.isEmpty ? album.title : "\(album.title) — \($0)" } ?? album.title
                return SiriNamedMediaItem(id: album.id, name: name, aliases: [album.title])
            }
        }
        for artist in [nil, "ada", "Artist 2", "  ", "nobody"] as [String?] {
            let fromCatalog = await SiriLibraryNamedItems.albums(artistName: artist, library: library)
            XCTAssertEqual(summary(fromCatalog), summary(memoryAlbums(artist?.trimmingCharacters(in: .whitespacesAndNewlines))),
                           "artist \(artist ?? "nil")")
        }
        let artists = await SiriLibraryNamedItems.artists(library: library)
        XCTAssertEqual(summary(artists), summary(library.visibleArtists.map { SiriNamedMediaItem(id: $0.id, name: $0.name) }))
    }

    func testSpokenWordBookClosureFromTheCatalogMatchesTheShelf() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        let books = [("/Books/Novel", "Novel", "Writer"), ("/Books/Series/Vol 1", "Series", "Author"),
                     ("/Books/Series/Vol 2", "Series", "Author"), ("/Books/Loose", nil, nil)]
        for (bookIndex, book) in books.enumerated() {
            for chapter in 1...4 {
                songs.append(Song(
                    id: "chapter-\(bookIndex)-\(chapter)", title: "Chapter \(chapter)",
                    albumTitle: book.1, artistName: book.2, trackNumber: chapter,
                    duration: 600, fileFormat: .m4a, filePath: "\(book.0)/\(String(format: "%02d", chapter)).m4b",
                    sourceID: chapter == 4 && bookIndex == 3 ? Self.sourceB : Self.sourceA
                ))
            }
        }
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "addSongs")
        let shelf = library.spokenWordSongs
        XCTAssertGreaterThanOrEqual(shelf.count, 12)
        let wholeShelf = SpokenWordBookGrouping.books(from: shelf.map { SpokenWordBookItem(song: $0) })
        let reader = try XCTUnwrap(library.readableCatalogReader)
        for seed in shelf.map(\.id) {
            let closure = try await reader.read { try $0.spokenBookClosureSongs(containingSongIDs: [seed]) }
            let closureBooks = SpokenWordBookGrouping.books(from: closure.map { SpokenWordBookItem(song: $0) })
            let expected = try XCTUnwrap(wholeShelf.first { book in book.items.contains { $0.id == seed } })
            XCTAssertEqual(closureBooks.first { $0.id == expected.id }.map(BookKey.init), BookKey(expected), "book of \(seed)")
        }
    }

    private struct BookKey: Equatable {
        let id: String
        let title: String
        let author: String?
        let resumeItemID: String?
        let lastListenedAt: Date?
        let items: [SpokenWordBookItem]

        init(_ book: SpokenWordBook) {
            lastListenedAt = book.lastListenedAt
            id = book.id
            title = book.title
            author = book.author
            resumeItemID = book.resumeItemID
            items = book.items.map { item in
                var item = item
                item.addedAt = item.addedAt.map {
                    Date(timeIntervalSinceReferenceDate: $0.timeIntervalSinceReferenceDate.rounded(.down))
                }
                return item
            }
        }
    }

    // MARK: - Smart playlists, discovery, Siri & offline filtering

    func testSmartPlaylistsMatchedOnTheCatalogMatchTheInMemoryEngine() async throws {
        let disabledSource = "dual-write-off"
        let library = makeLibrary(disabledSourceIDs: [disabledSource])
        var random = SmartPlaylistParityGenerator(state: 7)
        let titles = ["Blue", "blue moon", "Écho", "Night Ferry", "夜曲", "Harbour", "Rain", "Zebra", "alpha"]
        let artists = ["Ada", "Ada、Ben", "ben", "The Night", "周试声", "Carla feat. Ada"]
        let albums = ["Blue Room", "Mixtape", "Harbour Lights", "夜航纸船", "Zero"]
        let genres = ["Pop", "Rock/Pop", "Jazz", "Electronic", "Mandopop"]
        let composers = ["Zample", "Hitameshi", "Shiyano", "Bellmuster"]
        let moods = ["Chill", "Sad", "Energetic", "Romantic"]
        let languages = ["English", "Mandarin", "Japanese", "Instrumental"]
        let comments = ["Remaster", "Live", "24bit Studio", "Demo"]
        let sources = [Self.sourceA, Self.sourceB, disabledSource, AppleMusicLibraryService.systemSourceID]
        let now = Date()
        var songs: [Song] = []
        for index in 0..<120 {
            let album = random.chance(85) ? random.pick(albums) : nil
            var song = Song(
                id: "smart-\(index)",
                title: random.pick(titles) + (random.chance(30) ? " \(index % 7)" : ""),
                albumTitle: album,
                artistName: random.chance(90) ? random.pick(artists) : nil,
                albumArtistName: random.chance(40) ? random.pick(artists) : nil,
                trackNumber: random.chance(80) ? random.int(14) + 1 : nil,
                discNumber: random.chance(25) ? 2 : 1,
                duration: Double(60 + random.int(400)),
                fileFormat: random.pick([AudioFormat.flac, .mp3, .m4a]),
                filePath: "/Music/\(album ?? "Loose")/\(String(format: "%02d", random.int(20))) \(index).flac",
                sourceID: random.pick(sources),
                genre: random.chance(85) ? random.pick(genres) : nil,
                year: random.chance(80) ? 1990 + random.int(35) : nil
            )
            song.fileSize = Int64(1_000_000 + random.int(40) * 250_000)
            song.bitRate = random.chance(80) ? random.pick([128, 256, 320, 900, 1411]) : nil
            song.sampleRate = random.chance(80) ? random.pick([44_100, 48_000, 96_000, 192_000]) : nil
            song.composer = random.chance(55) ? random.pick(composers) : nil
            song.mood = random.chance(60) ? random.pick(moods) : nil
            song.language = random.chance(65) ? random.pick(languages) : nil
            song.comment = random.chance(45) ? random.pick(comments) : nil
            song.bpm = random.chance(70) ? 70 + random.int(110) : nil
            song.dateAdded = now.addingTimeInterval(-Double(random.int(90)) * 86_400 - Double(random.int(80_000)))
            songs.append(song)
        }
        library.addSongs(songs, affectedSourceIDs: Set(sources))
        await assertShadowMatches(library, "smart playlist fixture")

        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"))
        for song in songs where random.chance(35) {
            history.record(song: song, startedAt: now.addingTimeInterval(-3_600), listenedSec: 120)
        }
        let playlist = library.createPlaylist(name: "Parity", songIDs: songs.filter { _ in random.chance(25) }.map(\.id))
        let likedIDs = songs.filter { _ in random.chance(30) }.map(\.id)
        if !likedIDs.isEmpty {
            library.add(songIDs: likedIDs, toPlaylist: MusicLibrary.likedSongsPlaylistID)
        }
        for song in songs where random.chance(25) {
            library.updateLibraryReview(for: .song(song.id), rating: 1 + random.int(5), comment: "")
        }
        // 两边都读账本:先等上面的播放写完、账本打开,不然两次读之间写入落地,次数对不上。
        _ = try await history.historyDatabase()

        func rule() -> SmartPlaylistRule {
            let field = random.pick(SmartPlaylistField.allCases)
            let textOps: [SmartPlaylistOperator] = [.equals, .notEquals, .contains, .notContains]
            let numberOps: [SmartPlaylistOperator] = [.equals, .notEquals, .greaterThan, .lessThan, .between]
            switch field {
            case .title: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(titles + ["blue", "e"]))
            case .artistName: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(artists + ["ada"]))
            case .albumTitle: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(albums + ["room"]))
            case .albumArtist: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(artists + ["ada"]))
            case .composer: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(composers + ["zample"]))
            case .genre: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(genres + ["pop"]))
            case .mood: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(moods + ["sad"]))
            case .language: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(languages + ["english"]))
            case .comment: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(comments + ["live"]))
            case .directory: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(["/music", "album", "disc"]))
            case .fileFormat: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(["flac", "mp3", "m4a", "alac"]))
            case .sourceID: return SmartPlaylistRule(field: field, op: random.pick(textOps), value: random.pick(sources))
            case .year:
                let low = 1990 + random.int(30)
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: random.chance(50) ? "\(low)|\(low + 8)" : "\(low)")
            case .discNumber:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: random.chance(50) ? "1|2" : "\(1 + random.int(2))")
            case .bpm:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: random.chance(50) ? "85|140" : "110")
            case .fileSize:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: "2000000|6000000")
            case .bitRate:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: "200|1000")
            case .sampleRate:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: random.chance(50) ? "44100|96000" : "48000")
            case .playCount:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: "1|2")
            case .durationSec:
                return SmartPlaylistRule(field: field, op: random.pick(numberOps), value: "100.5|300")
            case .dateAdded, .lastPlayedAt:
                return SmartPlaylistRule(field: field, op: random.pick([.equals, .notEquals, .greaterThan, .lessThan]), value: "days:\(random.int(60))")
            case .isFavorite:
                return SmartPlaylistRule(field: field, op: random.pick([.equals, .notEquals]), value: random.chance(50) ? "true" : "false")
            case .rating:
                let op = random.pick(numberOps)
                return SmartPlaylistRule(field: field, op: op, value: op == .between ? "2|4" : "\(random.int(6))")
            case .isInPlaylist:
                return SmartPlaylistRule(field: field, op: random.pick([.equals, .notEquals]), value: playlist.id)
            }
        }

        func makeGroup(depth: Int) -> SmartPlaylistRuleGroup {
            let subgroups = (depth < 2 && random.chance(35))
                ? (0..<(1 + random.int(2))).map { _ in makeGroup(depth: depth + 1) }
                : []
            return SmartPlaylistRuleGroup(
                rules: (0..<(1 + random.int(2))).map { _ in rule() },
                combinator: random.chance(50) ? .and : .or,
                isExcluded: random.chance(20),
                subgroups: subgroups
            )
        }

        for step in 0..<60 {
            let groups = (0..<random.int(3)).map { _ in makeGroup(depth: 0) }
            let smart = SmartPlaylist(
                id: "parity-\(step)", name: "Parity \(step)", ruleGroups: groups,
                groupCombinator: random.chance(50) ? .and : .or,
                limit: random.chance(40) ? random.pick([3, 10, 40]) : nil,
                sortField: random.pick(SmartPlaylistSortField.allCases),
                sortDirection: random.chance(50) ? .ascending : .descending
            )
            let fromCatalog = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: history)
            let context = "step \(step)"
            if smart.sortField == .random {
                var unlimited = smart
                unlimited.limit = nil
                let allSongs = SmartPlaylistEngine.match(unlimited, in: library, history: history)
                let all = Set(allSongs.map(\.id))
                XCTAssertEqual(fromCatalog.count, min(smart.limit ?? .max, all.count), context)
                XCTAssertTrue(Set(fromCatalog).isSubset(of: all), context)
            } else {
                let inMemory = SmartPlaylistEngine.match(smart, in: library, history: history)
                XCTAssertEqual(fromCatalog, inMemory.map(\.id), context)
            }
        }
    }

    func testCatalogSmartPlaylistMatchWaitsForPlaysQueuedForTheLedger() async throws {
        let library = makeLibrary()
        let songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"))
        _ = try await history.historyDatabase()
        // 刚记下的这次播放排在一次慢写后面,匹配开始时还没写进账本。
        history.writeHistory(reset: false) { _ in Thread.sleep(forTimeInterval: 0.5) }
        history.record(song: songs[0], startedAt: Date().addingTimeInterval(-60), listenedSec: 120)
        let smart = SmartPlaylist(
            name: "Played", rules: [SmartPlaylistRule(field: .playCount, op: .greaterThan, value: "0")],
            sortField: .title, sortDirection: .ascending
        )
        let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: history)
        XCTAssertEqual(ids, [songs[0].id])
    }

    func testSmartPlaylistSummariesFillInFromTheCatalog() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"))
        let smart = SmartPlaylist(
            name: "Blue", ruleGroups: [SmartPlaylistRuleGroup(rules: [
                SmartPlaylistRule(field: .title, op: .contains, value: "blue")
            ])], sortField: .title, sortDirection: .ascending
        )
        func waitForSummary(_ expected: Int, _ step: String) async throws {
            for _ in 0..<400 where SmartPlaylistEngine.summary(smart, in: library, history: history)?.count != expected {
                try await Task.sleep(for: .milliseconds(5))
            }
            let memory = SmartPlaylistEngine.match(smart, in: library, history: history)
            XCTAssertEqual(memory.count, expected, step)
        }

        let blue = songs.filter { $0.title.localizedCaseInsensitiveContains("blue") }.count
        _ = SmartPlaylistEngine.summary(smart, in: library, history: history)
        try await waitForSummary(blue, "first match")

        songs[5].title = "Blue Comp"
        library.replaceSong(songs[5])
        await library.waitForCatalogMirror()
        try await waitForSummary(blue + 1, "after a catalog change")
    }

    func testHomeTopArtistsFromTheCatalogMatchTheInMemoryLibrary() async throws {
        let library = makeLibrary(disabledSourceIDs: [Self.sourceB])
        var songs = Self.fixture()
        for index in 0..<40 {
            songs.append(Song(
                id: "top-\(index)", title: "Top \(index)", albumTitle: "Top Album \(index % 6)",
                artistName: "Top Artist \(index % 25)", duration: 200, fileFormat: .flac,
                filePath: "/Music/Top/\(index).flac", sourceID: index % 7 == 0 ? Self.sourceB : Self.sourceA
            ))
        }
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "top artist fixture")
        let reader = try XCTUnwrap(library.catalogHost).reader

        func expected(_ names: [String], limit: Int) -> [String] {
            let visible = library.visibleArtists
            guard !names.isEmpty else { return visible.prefix(limit).map(\.id) }
            let byName = Dictionary(visible.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            var result: [String] = []
            var seen = Set<String>()
            for name in names {
                if let artist = byName[name], seen.insert(artist.id).inserted { result.append(artist.id) }
            }
            for artist in visible where result.count < limit && seen.insert(artist.id).inserted {
                result.append(artist.id)
            }
            return result
        }
        let histories: [[String]] = [
            [],
            ["Top Artist 3", "Ada", "Nobody", "top artist 4", "Top Artist 3", "Host", "Top Artist 7"],
            (0..<30).map { "Top Artist \($0)" },
        ]
        for names in histories {
            for limit in [5, 20] {
                let fromCatalog = try await HomeView.catalogTopArtists(reader: reader, historyNames: names, limit: limit)
                XCTAssertEqual(fromCatalog.map(\.id), expected(names, limit: limit), "\(names) limit \(limit)")
            }
        }
    }

    func testSiriCandidatesAndShortcutsFromTheCatalogMatchTheWholeLibrary() async throws {
        let library = makeLibrary()
        var songs = Self.fixture()
        for (index, title) in ["晴窗", "晚风", "海", "Hi", "初晴", "山海间"].enumerated() {
            var song = Song(id: "short-\(index)", title: title, albumTitle: "Short", artistName: "Ada", duration: 200,
                            fileFormat: .flac, filePath: "/Music/Short/\(index).flac", sourceID: Self.sourceA)
            song.dateAdded = Date(timeIntervalSince1970: 1_800_000_000 + Double(index % 3))
            songs.append(song)
        }
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        let reader = try XCTUnwrap(library.catalogHost?.reader)
        for (priority, limit) in [([String](), 10), (["short-4", "missing", "short-4"], 3), (["short-2"], 1), ([], 0)] {
            let fromCatalog = try await reader.read { catalog in
                try SiriSongCatalog.shortcuts(priorityIDs: priority, limit: limit) { body in
                    try catalog.forEachSong(.visibleMusic) { _, song in body(song) }
                }
            }
            let fromMemory = SiriSongCatalog.shortcuts(from: library.musicSongs, priorityIDs: priority, limit: limit)
            XCTAssertEqual(fromCatalog.map(\.id), fromMemory.map(\.id), "priority \(priority) limit \(limit)")
            // App 用的那条路:目录的一个版本上只看要看的行。
            let usedByTheApp = try await reader.read { catalog in
                try catalog.readingOneVersion { read in
                    try SiriSongCatalog.shortcuts(in: read, priorityIDs: priority, limit: limit)
                }.value
            }
            XCTAssertEqual(usedByTheApp.map(\.id), fromMemory.map(\.id), "on one version: priority \(priority) limit \(limit)")
        }

        let named = await SiriLibrarySongs.candidates(
            for: SiriMediaSearchQuery(kind: .song, mediaName: "Loose Track"), in: .music, library: library
        )
        XCTAssertEqual(named.map(\.id), songs.filter { $0.title == "Loose Track" }.map(\.id))
    }

    // MARK: - Whole-library streaming export & auto-continuation

    private func exportContent(_ data: Data) throws -> NSDictionary {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let tombstones = object["deletedSongIdentities"] as? [String] { object["deletedSongIdentities"] = tombstones.sorted() }
        return object as NSDictionary
    }

    private func exportedData(_ export: MusicLibrary.PortableSnapshotExport, _ step: String) throws -> Data {
        guard case .snapshot(let data) = export else {
            XCTFail("\(step): not exported: \(export)")
            throw CancellationError()
        }
        return data
    }

    private func exportSummary(_ export: MusicLibrary.PortableSnapshotExport) -> String {
        switch export {
        case .snapshot(let data): "snapshot \(data.count)"
        case .tooLarge(let count): "tooLarge \(count)"
        case .unavailable: "unavailable"
        }
    }

    func testWholeLibrarySnapshotExportsFromTheCatalogWithByteLimitAndConsistency() async throws {
        let songs = Self.fixture(prefix: "exp")
        let library = try makeLaunchedTwin("exp", songs: songs).library
        let playlist = library.createPlaylist(name: "Kept", songIDs: [songs[0].id, songs[4].id])
        library.setLiked(songID: songs[1].id, isLiked: true, propagatesServerMutation: false)
        library.recordPlayback(of: songs[2].id)
        _ = library.deleteSongs([songs[9]])
        try library.removeSongsFromThisDevice([songs[6]])
        await assertShadowMatches(library, "fixture")

        let limit = 64 * 1024 * 1024
        let exported = try exportedData(await library.portableSnapshotIncludingSongs(byteLimit: limit), "exported")
        let tight = exportSummary(await library.portableSnapshotIncludingSongs(byteLimit: exported.count - 1))
        let half = exportSummary(await library.portableSnapshotIncludingSongs(byteLimit: exported.count / 2))
        XCTAssertTrue(tight.hasPrefix("tooLarge"))
        XCTAssertTrue(half.hasPrefix("tooLarge"))
        let content = try exportContent(exported)
        XCTAssertEqual((content["songs"] as? [Any])?.count, songs.count - 1)
        XCTAssertEqual((content["playlistSongIDs"] as? [String: [String]])?[playlist.id], [songs[0].id, songs[4].id])
    }

    func testTheWholeLibraryExportFromTheCatalogIsOnePictureWhileTheLibraryChanges() async throws {
        let songs = Self.fixture(prefix: "exc")
        let library = try makeLaunchedTwin("exc", songs: songs).library
        await assertShadowMatches(library, "fixture")
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
        let limit = 64 * 1024 * 1024
        let before = try exportedData(await library.portableSnapshotIncludingSongs(byteLimit: limit), "before")
        @Sendable func change(_ work: @escaping @MainActor @Sendable () -> Void) {
            DispatchQueue.global().sync {
                let start = (try? catalog.revision()) ?? 0
                DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
                let deadline = Date().addingTimeInterval(5)
                while ((try? catalog.revision()) ?? 0) == start, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            }
        }

        let during = CatalogExportPages()
        library.catalogExportPageDidEncodeForTesting = { page in
            guard during.note(page) == 1, page == 1 else { return }
            change {
                _ = library.deleteSongs([songs[5]])
                library.updateLyricsText([songs[3].id: "committed during the stream"])
                library.setLiked(songID: songs[4].id, isLiked: true, propagatesServerMutation: false)
            }
        }
        let duringExport = try exportedData(await library.portableSnapshotIncludingSongs(byteLimit: limit), "during the stream")
        XCTAssertEqual(during.all, [0, 1])
        XCTAssertEqual(duringExport, before)
        library.catalogExportPageDidEncodeForTesting = nil

        let after = try exportedData(await library.portableSnapshotIncludingSongs(byteLimit: limit), "after")
        let afterSongs = ((try exportContent(after))["songs"] as? [[String: Any]]) ?? []
        XCTAssertFalse(afterSongs.contains { $0["id"] as? String == songs[5].id })
        XCTAssertEqual(afterSongs.first { $0["id"] as? String == songs[3].id }?["lyricsText"] as? String, "committed during the stream")
    }

    func testAlbumOnlyArtistSongsResolveFromCatalogCredits() async throws {
        let songs = Self.fixture(prefix: "aoa")
        let compilation = (0..<8).map { n -> Song in
            var song = Song(
                id: "aoa-va\(n)", title: "Hit \(n)", albumTitle: n < 5 ? "Now Volume 1" : "Now Volume 2",
                artistName: "Singer \(n)", albumArtistName: "Various Artists", trackNumber: 8 - n,
                duration: 200, fileFormat: .flac, filePath: "Music/Compilations/\(n < 5 ? 1 : 2)/\(n).flac",
                sourceID: Self.sourceA
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_400_000 + Double(n))
            return song
        }
        let library = try makeLaunchedTwin("aoa", songs: songs, extra: compilation).library
        await assertShadowMatches(library, "fixture")
        let various = try XCTUnwrap(library.visibleAlbumArtists.first { $0.name == "Various Artists" })
        let resolved = library.songs(forArtist: various.id).map(\.id)
        // 夹具里的「Mixtape」没有专辑艺人、三首歌艺人各不相同:按同一文件夹归成合辑,也算在「Various Artists」名下。
        let mixtape = songs.filter { $0.albumTitle == "Mixtape" }.map(\.id)
        XCTAssertEqual(Set(resolved), Set(compilation.map(\.id)).union(mixtape))
    }
}

struct SmartPlaylistParityGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }

    mutating func int(_ bound: Int) -> Int { Int(next() >> 33) % bound }
    mutating func chance(_ percent: Int) -> Bool { int(100) < percent }
    mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
}

private final class CatalogExportPages: @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [Int] = []

    var all: [Int] { lock.withLock { pages } }

    func note(_ page: Int) -> Int {
        lock.withLock {
            pages.append(page)
            return pages.filter { $0 == page }.count
        }
    }
}
