import Foundation
import Testing
@testable import PrimuseKit

@Suite("Folder rescan ancestor recovery and display names")
struct SourceSyncSubtreePolicyFolderRescanTests {
    @Test("restoringPathAncestors assigns path-derived display names to synthesized directories")
    func restoringPathAncestorsSetsDisplayNames() {
        let file = SourceSyncIndexedItem(
            stableKey: "legacy-song",
            path: "/15.音频/故宫三部曲/CD1/01.ape",
            displayName: "01.ape",
            parentPath: "/15.音频/故宫三部曲/CD1",
            isDirectory: false,
            songIDs: ["song-1"],
            size: 1_000,
            modifiedDate: nil,
            revision: nil
        )
        let index = SourceSyncSubtreePolicy.restoringPathAncestors(
            in: ["legacy-song": file],
            selectedRoots: ["/15.音频"]
        )
        let directories = Dictionary(
            uniqueKeysWithValues: index.values.filter(\.isDirectory).map { ($0.path, $0.displayName) }
        )
        #expect(directories == [
            "/15.音频/故宫三部曲": "故宫三部曲",
            "/15.音频/故宫三部曲/CD1": "CD1",
        ])
    }

    @Test("ensuringFolderAncestors repairs legacy nil names and links newly rescanned hierarchical folders")
    func ensuringHierarchicalAncestorsRepairsAndLinksNewFolders() {
        let brokenSibling = SourceSyncIndexedItem(
            stableKey: "path:/15.音频/sibling",
            path: "/15.音频/Sibling",
            displayName: nil,
            parentPath: "/15.音频",
            isDirectory: true,
            songIDs: [],
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let newFile = SourceSyncIndexedItem(
            stableKey: "baidu:1001",
            path: "/15.音频/NewAlbum/Disc1/01.flac",
            displayName: "01.flac",
            parentPath: "/15.音频/NewAlbum/Disc1",
            isDirectory: false,
            songIDs: ["song-new"],
            size: 2_000,
            modifiedDate: nil,
            revision: nil
        )
        let index = SourceSyncIndex([
            brokenSibling.stableKey: brokenSibling,
            newFile.stableKey: newFile,
        ])

        let repaired = SourceSyncSubtreePolicy.ensuringFolderAncestors(
            in: index,
            roots: ["/15.音频/NewAlbum", "/15.音频/EmptyAlbum"],
            selectedRoots: ["/15.音频"],
            candidates: ["/15.音频/NewAlbum", "/15.音频", "/"],
            sourceType: .baiduPan,
            seenEpoch: 4
        ) { _ in nil }

        let directories = Dictionary(
            uniqueKeysWithValues: repaired.values.filter(\.isDirectory).map { ($0.path, ($0.parentPath, $0.displayName)) }
        )
        #expect(directories["/15.音频"] == nil)
        #expect(directories["/15.音频/Sibling"]?.0 == "/15.音频")
        #expect(directories["/15.音频/Sibling"]?.1 == "Sibling")
        #expect(directories["/15.音频/NewAlbum"]?.0 == "/15.音频")
        #expect(directories["/15.音频/NewAlbum"]?.1 == "NewAlbum")
        #expect(directories["/15.音频/NewAlbum/Disc1"]?.0 == "/15.音频/NewAlbum")
        #expect(directories["/15.音频/NewAlbum/Disc1"]?.1 == "Disc1")
        #expect(directories["/15.音频/EmptyAlbum"]?.0 == "/15.音频")
        #expect(directories["/15.音频/EmptyAlbum"]?.1 == "EmptyAlbum")
    }

    @Test("ensuringFolderAncestors links opaque-ID rescanned folders up to the selected root")
    func ensuringOpaqueAncestorsLinksToScanRoot() {
        let childDir = SourceSyncIndexedItem(
            stableKey: "disc-id",
            path: "disc-id",
            displayName: "Disc 1",
            parentPath: "album-id",
            isDirectory: true,
            songIDs: [],
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let track = SourceSyncIndexedItem(
            stableKey: "track-id",
            path: "track-id",
            displayName: "01.flac",
            parentPath: "disc-id",
            isDirectory: false,
            songIDs: ["song-1"],
            size: 512,
            modifiedDate: nil,
            revision: nil
        )
        let names = ["album-id": "Palace", "artist-id": "SENS", "music-id": "Music"]
        let updated = SourceSyncSubtreePolicy.ensuringFolderAncestors(
            in: SourceSyncIndex([childDir.stableKey: childDir, track.stableKey: track]),
            roots: ["album-id"],
            selectedRoots: ["music-id"],
            candidates: ["album-id", "artist-id", "music-id", "/"],
            sourceType: .pan115,
            seenEpoch: 2
        ) { names[$0] }

        let directories = Dictionary(
            uniqueKeysWithValues: updated.values.filter(\.isDirectory).map { ($0.path, ($0.parentPath, $0.displayName)) }
        )
        #expect(directories["music-id"] == nil)
        #expect(directories["artist-id"]?.0 == "music-id")
        #expect(directories["artist-id"]?.1 == "SENS")
        #expect(directories["album-id"]?.0 == "artist-id")
        #expect(directories["album-id"]?.1 == "Palace")
        #expect(directories["disc-id"]?.0 == "album-id")
    }

    @Test("attachingProviderHierarchy falls back to last path component and prefers named duplicate directories")
    func attachingProviderHierarchyHealsNilNamesAndDuplicates() throws {
        let syncIndex = SourceSyncIndex([
            "path:/15.音频/故宫": SourceSyncIndexedItem(
                stableKey: "path:/15.音频/故宫",
                path: "/15.音频/故宫",
                displayName: nil,
                parentPath: "/15.音频",
                isDirectory: true,
                songIDs: [],
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "path:/15.音频/故宫/01.ape": SourceSyncIndexedItem(
                stableKey: "path:/15.音频/故宫/01.ape",
                path: "/15.音频/故宫/01.ape",
                displayName: nil,
                parentPath: "/15.音频/故宫",
                isDirectory: false,
                songIDs: ["s1"],
                size: 100,
                modifiedDate: nil,
                revision: nil
            ),
        ])
        let descriptor = LibraryFolderSourceDescriptor(
            sourceID: "baidu",
            displayName: "百度网盘",
            scanRoots: ["/15.音频"],
            pathSemantics: .hierarchical
        ).attachingProviderHierarchy(syncIndex: syncIndex, rootDisplayNames: [:], usesIndexedRoots: false)
        let song = Song(
            id: "s1",
            title: "Palace",
            fileFormat: .ape,
            filePath: "/15.音频/故宫/01.ape",
            sourceID: "baidu"
        )
        let folderIndex = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: [song])
        let rootID = LibraryFolderNodeID(sourceID: "baidu", kind: .scanRoot, normalizedRelativePath: "/15.音频")
        let children = folderIndex.children(of: rootID)
        #expect(children.count == 1)
        #expect(children[0].displayName == "故宫")

        let opaqueIndex = SourceSyncIndex([
            "dup-nil": SourceSyncIndexedItem(
                stableKey: "dup-nil",
                path: "folder-1",
                displayName: nil,
                parentPath: "root-id",
                isDirectory: true,
                songIDs: [],
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "dup-named": SourceSyncIndexedItem(
                stableKey: "dup-named",
                path: "folder-1",
                displayName: "Real Name",
                parentPath: "root-id",
                isDirectory: true,
                songIDs: [],
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "track": SourceSyncIndexedItem(
                stableKey: "track",
                path: "file-1",
                displayName: "song.flac",
                parentPath: "folder-1",
                isDirectory: false,
                songIDs: ["o1"],
                size: 100,
                modifiedDate: nil,
                revision: nil
            ),
        ])
        let opaqueDescriptor = LibraryFolderSourceDescriptor(
            sourceID: "drive",
            displayName: "Drive",
            scanRoots: ["root-id"],
            pathSemantics: .opaque
        ).attachingProviderHierarchy(
            syncIndex: opaqueIndex,
            rootDisplayNames: ["root-id": "Music"],
            usesIndexedRoots: false
        )
        let opaqueSong = Song(id: "o1", title: "Track", fileFormat: .flac, filePath: "file-1", sourceID: "drive")
        let opaqueFolders = LibraryFolderIndexBuilder.build(sources: [opaqueDescriptor], songs: [opaqueSong])
        let opaqueRoot = LibraryFolderNodeID(sourceID: "drive", kind: .scanRoot, normalizedRelativePath: "root-id")
        #expect(opaqueFolders.children(of: opaqueRoot).map(\.displayName) == ["Real Name"])
    }
}
