import Foundation
import Testing
@testable import PrimuseKit

@Suite("Displayed folder counts")
struct LibraryFolderDisplayedCountTests {
    @Test("Counts match browsing for collapsed roots, multiple roots and unresolved songs", arguments: [
        ["/"], ["/One", "/Two"]
    ])
    func matchesVisibleFolders(roots: [String]) throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "local", displayName: "Music", scanRoots: roots,
            pathSemantics: .hierarchical, pathEncoding: .native
        )
        let paths = ["/One/Album/a.flac", "/One/Album/Disc/b.flac", "/Two/c.flac", "", "../unknown.flac"]
        let songs = paths.enumerated().map { offset, path in
            Song(id: "song-\(offset)", title: "Track \(offset)", duration: 180,
                 fileFormat: .flac, filePath: path, sourceID: "local",
                 dateAdded: Date(timeIntervalSince1970: 0))
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "local"))
        var nodes = [sourceNode]
        var cursor = 0
        while cursor < nodes.count {
            let node = nodes[cursor]
            let ids = LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: node.id)
            #expect(LibraryFolderBrowsePolicy.displayedChildCount(in: index, of: node.id) == ids.count)
            #expect(ids == LibraryFolderBrowsePolicy.displayedChildren(in: index, of: node.id).map(\.id))
            nodes.append(contentsOf: index.children(of: node.id))
            cursor += 1
        }
        #expect(LibraryFolderBrowsePolicy.displayedChildCount(in: index, of: sourceNode.id) == 2)
        let top = LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: sourceNode.id)
        #expect(top.compactMap { index.node(withID: $0)?.displayName } == ["One", "Two"])
        #expect(top.allSatisfy { $0.kind == (roots.count == 1 ? .folder : .scanRoot) })
        let missing = LibraryFolderNodeID(sourceID: "missing", kind: .source, normalizedRelativePath: "/")
        #expect(LibraryFolderBrowsePolicy.displayedChildCount(in: index, of: missing) == 0)
    }

    @Test("Song library rows keep scan roots and reverse names inside each indexed kind")
    func indexedChildOrder() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "local", displayName: "Music", scanRoots: ["/Music"], pathSemantics: .hierarchical
        )
        let songs = (0..<2_048).map { number in
            Song(id: "s-\(number)", title: "Track", fileFormat: .flac,
                 filePath: "/Music/Folder \(number)/track.flac", sourceID: "local")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let parent = try #require(index.sourceNodeIDs.first)
        let root = try #require(index.children(of: parent).first { $0.kind == .scanRoot })
        typealias Rows = LibrarySongListFolderOrder.ChildIDs
        #expect(Rows(index: index, parent: parent, listOrder: nil).first == root.id)
        let normal = Rows(index: index, parent: root.id, listOrder: nil)
        let descending = Rows(index: index, parent: root.id, listOrder: .titleDescending)
        #expect(normal.count == 2_048)
        #expect(Array(index.subtreeIDs(of: parent).prefix(4)) == [parent, root.id, normal[0], normal[1]])
        #expect(index.firstSongIDs(in: parent, limit: 2, where: { _ in true }) == ["s-0", "s-1"])
        #expect(index.firstSongIDs(in: parent, limit: 1, where: { _ in true }, isCancelled: { true }).isEmpty)
        #expect(descending.count == normal.count)
        for position in [0, 1, 1_024, 2_047] {
            #expect(descending[position] == normal[normal.count - 1 - position])
        }
        #expect(Rows(index: nil, parent: root.id, listOrder: nil).isEmpty)
        #expect(Rows(index: index, parent: normal[0], listOrder: .titleDescending).isEmpty)
    }

    @Test("Virtual collections count as separate entries")
    func countsVirtualCollections() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "remote", displayName: "Music", scanRoots: ["/"],
            pathSemantics: .hierarchical, pathEncoding: .native
        )
        let song = Song(id: "one", title: "Track", fileFormat: .flac, filePath: "opaque", sourceID: "remote")
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [song], virtualCollections: [
            .init(sourceID: "remote", identity: "all", displayName: "Songs", kind: .librarySongs, songIDs: []),
            .init(sourceID: "remote", identity: "favorites", displayName: "Favorites", kind: .playlist, songIDs: ["one"]),
            .init(sourceID: "remote", identity: "mix", displayName: "Mix", kind: .playlist, songIDs: ["one"])
        ])
        let sourceNode = try #require(index.sourceNode(for: "remote"))
        #expect(LibraryFolderBrowsePolicy.displayedChildCount(in: index, of: sourceNode.id) == 3)
        let ids = LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: sourceNode.id)
        #expect(ids.compactMap { index.node(withID: $0)?.displayName } == ["Songs", "Favorites", "Mix"])
        for order in [LibrarySongSortOrder.titleDescending, .fileNameDescending, .artistDescending, .title] {
            let rows = LibrarySongListFolderOrder.ChildIDs(index: index, parent: sourceNode.id, listOrder: order)
            let expected = LibrarySongListFolderOrder.childNodes(index.children(of: sourceNode.id), listOrder: order)
            #expect(Array(rows) == expected.map(\.id))
        }
        #expect(ids.allSatisfy { index.directSongIDs(in: $0) == ["one"] })
    }
}
