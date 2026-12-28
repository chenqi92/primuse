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

    @Test("A normalized parent with no direct songs only searches its indexed descendants")
    func normalizedParent() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let source = LibraryFolderSourceDescriptor(
            sourceID: "src-1", displayName: "Library", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let songs = [
            makeSong(id: "live", title: "Find 100%_Live", path: "/Music/Rock/Live/01.flac"),
            makeSong(id: "bonus", title: "Find bonus", path: "/Music/Rock/Live/Bonus/02.flac"),
            makeSong(id: "alt", title: "Find 1000 Live", path: "/Music/Rock/Demos/02.flac"),
            makeSong(id: "other", title: "Find 100%_Live", path: "/Music/Rockabilly/03.flac"),
            makeSong(id: "root", title: "Find root", path: "/Music/04.flac")
        ]
        try catalog.apply(upserts: songs)
        let index = try LibraryFolderIndexBuilder.build(
            sources: [source],
            catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
        let root = try #require(index.sourceNodeIDs.first)
        let parent = try #require(LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: root).first {
            $0.normalizedRelativePath == "/music/rock"
        })
        let found = try catalog.searchSongsInFolder(nodeID: parent, index: index, query: "100%_")
        #expect(found.directMatches.isEmpty)
        #expect(found.subfolderMatches.map(\.song.id) == ["live"])
        #expect(found.subfolderMatches.map(\.relativeSubfolder) == ["Live"])
        let folded = try catalog.searchSongsInFolder(nodeID: root, index: index, query: "Find")
        #expect(folded.directMatches.map(\.id) == ["root"])
        #expect(folded.subfolderMatches.map(\.relativeSubfolder) == ["Rock/Demos", "Rock/Live", "Rock/Live/Bonus", "Rockabilly"])
    }

    @Test("Opaque IDs stay in the displayed bucket, stop at the cap and observe cancellation")
    func opaqueBucket() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let source = LibraryFolderSourceDescriptor(
            sourceID: "src-1", displayName: "Server", scanRoots: [], pathSemantics: .opaque
        )
        let songs = (0..<1_804).map { makeSong(id: "id\($0)", title: "Song \($0)", path: "server/id\($0)") }
        try catalog.apply(upserts: songs)
        let index = try LibraryFolderIndexBuilder.build(
            sources: [source],
            catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
        let root = try #require(index.sourceNodeIDs.first)
        let found = try catalog.searchSongsInFolder(nodeID: root, index: index, query: "Song", limitPerSection: 7)
        #expect(found.directMatches.count == 7)
        #expect(found.subfolderMatches.isEmpty)
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try catalog.searchSongsInFolder(nodeID: root, index: index, query: "Absent") {
                checks += 1
                return checks >= 3
            }
        }
    }
}
