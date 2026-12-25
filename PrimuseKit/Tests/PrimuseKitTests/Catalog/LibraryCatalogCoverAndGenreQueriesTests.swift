import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library catalog cover probe and genre queries")
struct LibraryCatalogCoverAndGenreQueriesTests {
    @Test("firstSongWithCover returns nil when no song has a cover and returns the first covered song in rowid order")
    func firstSongWithCoverRespectsOrderAndScope() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-cover-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("c.sqlite").path)

        #expect(try catalog.firstSongWithCover(in: .visibleMusic) == nil)

        var noCover1 = Song(
            id: "s-1", title: "No Cover 1", albumTitle: "A", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/a/1.flac", sourceID: "src-a"
        )
        noCover1.coverArtFileName = nil
        var emptyCover = Song(
            id: "s-2", title: "Empty Cover", albumTitle: "A", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/a/2.flac", sourceID: "src-a"
        )
        emptyCover.coverArtFileName = ""
        try catalog.apply(upserts: [noCover1, emptyCover])
        #expect(try catalog.firstSongWithCover(in: .visibleMusic) == nil)

        var disabledCover = Song(
            id: "s-3", title: "Disabled Cover", albumTitle: "B", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/b/3.flac", sourceID: "src-disabled"
        )
        disabledCover.coverArtFileName = "disabled.jpg"
        var coverFirst = Song(
            id: "s-4", title: "First Cover", albumTitle: "C", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/c/4.flac", sourceID: "src-a"
        )
        coverFirst.coverArtFileName = "cover-4.jpg"
        var coverSecond = Song(
            id: "s-5", title: "Second Cover", albumTitle: "D", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/d/5.flac", sourceID: "src-b"
        )
        coverSecond.coverArtFileName = "cover-5.jpg"
        try catalog.apply(upserts: [disabledCover, coverFirst, coverSecond])
        try catalog.setSourceEnabled(false, sourceID: "src-disabled")

        #expect(try catalog.firstSongWithCover(in: .visibleMusic)?.id == "s-4")
        #expect(try catalog.firstSongWithCover(in: LibrarySongScope(kinds: [.music], sourceID: "src-b"))?.id == "s-5")
        #expect(try catalog.firstSongWithCover(in: .everything)?.id == "s-3")
    }

    @Test("genreAlbums returns bounded year-desc title-asc albums and genreBackdropSong prefers covered track")
    func genreAlbumsAndBackdrop() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-genre-albums-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("c.sqlite").path)

        var older = Song(
            id: "g-1", title: "Track 1", albumTitle: "Beta", artistName: "Band",
            duration: 200, fileFormat: .flac, filePath: "/rock/1.flac", sourceID: "src-a",
            genre: "Rock", year: 2018
        )
        older.coverArtFileName = nil
        var newer = Song(
            id: "g-2", title: "Track 2", albumTitle: "Alpha", artistName: "Band",
            duration: 210, fileFormat: .flac, filePath: "/rock/2.flac", sourceID: "src-a",
            genre: "Rock", year: 2023
        )
        newer.coverArtFileName = "rock-cover.jpg"
        let sameYearSecond = Song(
            id: "g-3", title: "Track 3", albumTitle: "Zeta", artistName: "Band",
            duration: 180, fileFormat: .flac, filePath: "/rock/3.flac", sourceID: "src-a",
            genre: "Rock", year: 2023
        )
        let otherGenre = Song(
            id: "g-4", title: "Jazz 1", albumTitle: "Blue", artistName: "Miles",
            duration: 240, fileFormat: .flac, filePath: "/jazz/1.flac", sourceID: "src-a",
            genre: "Jazz", year: 2024
        )
        try catalog.apply(upserts: [older, newer, sameYearSecond, otherGenre])

        let genres = try catalog.genres()
        let rock = try #require(genres.first { $0.name == "Rock" })
        let full = try catalog.genreAlbums(genreID: rock.id)
        #expect(full.totalCount == 3)
        #expect(full.albums.map(\.title) == ["Alpha", "Zeta", "Beta"])

        let capped = try catalog.genreAlbums(genreID: rock.id, limit: 2)
        #expect(capped.totalCount == 3)
        #expect(capped.albums.count == 2)

        let backdrop = try catalog.genreBackdropSong(genreID: rock.id)
        #expect(backdrop?.id == "g-2")
        let preferredBackdrop = try catalog.genreBackdropSong(genreID: rock.id, preferredIDs: ["g-1"])
        #expect(preferredBackdrop?.id == "g-1")
    }
}
