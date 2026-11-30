import Foundation
import Testing
@testable import PrimuseKit

@Suite("Local source default folder hierarchy")
struct LocalSourceFolderIndexTests {
    private func makeSong(id: String, path: String, sourceID: String) -> Song {
        Song(
            id: id,
            title: id,
            fileFormat: .flac,
            filePath: path,
            sourceID: sourceID,
            fileSize: 1024
        )
    }

    @Test("Local source with nil extraConfig preserves subfolders instead of collapsing into Uncategorized")
    func localSourceWithoutExtraConfigPreservesFolderHierarchy() throws {
        let source = MusicSource(
            id: "mac-local-ssd",
            name: "External SSD",
            type: .local,
            basePath: "/Volumes/ExternalSSD/Music",
            extraConfig: nil
        )
        let descriptor = LibraryFolderSourceDescriptor(source: source)
        #expect(descriptor.scanRoots == ["/"])

        let songs = [
            makeSong(id: "s1", path: "/ArtistA/Album1/01.flac", sourceID: source.id),
            makeSong(id: "s2", path: "/ArtistA/Album1/02.flac", sourceID: source.id),
            makeSong(id: "s3", path: "/ArtistB/01.flac", sourceID: source.id),
            makeSong(id: "s4", path: "/RootSingle.flac", sourceID: source.id),
        ]
        let index = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: source.id))
        let topChildren = index.children(of: sourceNode.id)
        #expect(topChildren.map(\.kind) == [.scanRoot])

        let scanRoot = try #require(topChildren.first)
        #expect(scanRoot.directSongCount == 1)
        #expect(scanRoot.descendantSongCount == 4)

        let folders = LibraryFolderBrowsePolicy.displayedChildren(in: index, of: sourceNode.id)
        #expect(folders.map(\.displayName) == ["ArtistA", "ArtistB"])
        #expect(folders.allSatisfy { $0.kind == .folder })

        let artistA = try #require(folders.first { $0.displayName == "ArtistA" })
        let albums = index.children(of: artistA.id)
        #expect(albums.map(\.displayName) == ["Album1"])
        #expect(albums.first?.directSongCount == 2)
    }

    @Test("Directory-scoped sources with empty scannedDirectories remain Uncategorized")
    func directoryScopedSourceWithEmptyRootsRemainsUncategorized() throws {
        let smb = MusicSource(id: "smb-empty", name: "NAS", type: .smb, extraConfig: nil)
        let descriptor = LibraryFolderSourceDescriptor(source: smb)
        #expect(descriptor.scanRoots.isEmpty)

        let song = makeSong(id: "s1", path: "/Music/Album/01.flac", sourceID: smb.id)
        let index = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: [song])
        let sourceNode = try #require(index.sourceNode(for: smb.id))
        #expect(index.children(of: sourceNode.id).map(\.kind) == [.uncategorized])
    }

    @Test("Opaque whole-library sources with empty extraConfig keep empty scanRoots")
    func opaqueWholeLibrarySourceKeepsEmptyScanRoots() {
        let jellyfin = MusicSource(id: "jf", name: "Jellyfin", type: .jellyfin, extraConfig: nil)
        let descriptor = LibraryFolderSourceDescriptor(source: jellyfin)
        #expect(descriptor.pathSemantics == .opaque)
        #expect(descriptor.scanRoots.isEmpty)
    }
}
