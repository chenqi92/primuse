import Foundation
import Testing
@testable import PrimuseKit

@Suite("LibraryCatalog In-Folder Search")
struct LibraryCatalogFolderSearchTests {
    private func makeSong(id: String, title: String, path: String, sourceID: String = "src-1") -> Song {
        Song(
            id: id,
            title: title,
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: path,
            sourceID: sourceID
        )
    }

    @Test("Separates direct folder matches from subfolder matches and excludes sibling folders")
    func searchesDirectAndSubfolderMatchesSeparately() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = [
            makeSong(id: "s1", title: "Midnight Drive", path: "/Music/Rock/Midnight Drive.flac"),
            makeSong(id: "s2", title: "Sunset", path: "/Music/Rock/Sunset.flac"),
            makeSong(id: "s3", title: "Midnight Live", path: "/Music/Rock/Live 2024/Midnight Live.flac"),
            makeSong(id: "s4", title: "Midnight Acoustic", path: "/Music/Rock/Live 2024/Bonus/Midnight Acoustic.flac"),
            makeSong(id: "s5", title: "Midnight Jazz", path: "/Music/Jazz/Midnight Jazz.flac"),
        ]
        try catalog.apply(upserts: songs)

        let results = try catalog.searchSongsInFolder(
            sourceID: "src-1",
            directory: "/Music/Rock",
            query: "Midnight"
        )

        #expect(results.directMatches.map(\.id) == ["s1"])
        #expect(results.subfolderMatches.map(\.song.id) == ["s3", "s4"])
        #expect(results.subfolderMatches.map(\.relativeSubfolder) == ["Live 2024", "Live 2024/Bonus"])
    }

    @Test("Empty or whitespace query returns empty results cleanly")
    func handlesEmptyQuery() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [makeSong(id: "s1", title: "Track", path: "/Music/Track.flac")])
        let results = try catalog.searchSongsInFolder(sourceID: "src-1", directory: "/Music", query: "   ")
        #expect(results.isEmpty)
    }
}
