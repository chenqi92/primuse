import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library folder index reuse across song pages")
struct LibraryFolderIndexReuseTests {
    private let source = LibraryFolderSourceDescriptor(
        sourceID: "source",
        displayName: "Source",
        scanRoots: ["/"],
        pathSemantics: .hierarchical
    )

    private func key(
        songsRevision: UInt64 = 1,
        collectionRevision: Int = 1,
        token: UUID,
        virtualCollectionRevision: Int = 0,
        hierarchyRevision: Int = 0,
        sources: [LibraryFolderSourceDescriptor]? = nil
    ) -> LibraryFolderIndexReuseKey {
        LibraryFolderIndexReuseKey(
            songsRevision: songsRevision,
            collectionRevision: collectionRevision,
            replacementToken: token,
            virtualCollectionRevision: virtualCollectionRevision,
            hierarchyRevision: hierarchyRevision,
            sources: sources ?? [source]
        )
    }

    private func index(_ paths: [String]) -> LibraryFolderIndex {
        LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: paths.enumerated().map { offset, path in
                Song(
                    id: "song-\(offset)",
                    title: path,
                    duration: 180,
                    fileFormat: .flac,
                    filePath: path,
                    sourceID: "source",
                    dateAdded: Date(timeIntervalSince1970: 0)
                )
            }
        )
    }

    @Test("A new page gets the index built from the same inputs")
    func reusesMatchingInputs() {
        let cache = LibraryFolderIndexReuseCache()
        let token = UUID()
        let built = index(["/A/one.flac", "/B/two.flac"])
        #expect(cache.index(for: key(token: token)) == nil)
        #expect(cache.store(built, for: key(token: token)) == nil)
        #expect(cache.index(for: key(token: token)) === built)
    }

    @Test("Any changed input means building again", arguments: [
        "songs", "collection", "token", "playlists", "hierarchy", "sources",
    ])
    func rejectsChangedInputs(input: String) {
        let cache = LibraryFolderIndexReuseCache()
        let token = UUID()
        cache.store(index(["/A/one.flac"]), for: key(token: token))
        let changed: LibraryFolderIndexReuseKey = switch input {
        case "songs": key(songsRevision: 2, token: token)
        case "collection": key(collectionRevision: 2, token: token)
        case "token": key(token: UUID())
        case "playlists": key(token: token, virtualCollectionRevision: 1)
        case "hierarchy": key(token: token, hierarchyRevision: 1)
        default: key(token: token, sources: [LibraryFolderSourceDescriptor(
            sourceID: "source",
            displayName: "Renamed",
            scanRoots: ["/"],
            pathSemantics: .hierarchical
        )])
        }
        #expect(cache.index(for: changed) == nil)
    }

    @Test("Storing a newer index hands back the one it replaces")
    func storeReturnsReplacedIndex() {
        let cache = LibraryFolderIndexReuseCache()
        let first = index(["/A/one.flac"])
        let second = index(["/A/one.flac", "/C/three.flac"])
        let oldKey = key(token: UUID())
        let newKey = key(collectionRevision: 2, token: UUID())
        cache.store(first, for: oldKey)
        #expect(cache.store(first, for: oldKey) == nil)
        #expect(cache.store(second, for: newKey) === first)
        #expect(cache.index(for: oldKey) == nil)
        #expect(cache.index(for: newKey) === second)
    }

    @Test("A tag-only replacement moves the same index to the new token")
    func rekeysOnlyTheSameIndexUnderTheSameInputs() {
        let cache = LibraryFolderIndexReuseCache()
        let built = index(["/A/one.flac"])
        let oldKey = key(token: UUID())
        let newKey = oldKey.replacingToken(UUID())
        cache.store(built, for: oldKey)

        // 另一份索引、或者记在别的输入下时不动。
        #expect(!cache.rekey(index(["/A/one.flac"]), from: oldKey, to: newKey))
        #expect(!cache.rekey(built, from: key(collectionRevision: 9, token: oldKey.replacementToken), to: newKey))
        #expect(cache.index(for: oldKey) === built)

        #expect(cache.rekey(built, from: oldKey, to: newKey))
        #expect(cache.index(for: oldKey) == nil)
        #expect(cache.index(for: newKey) === built)
        #expect(newKey.collectionRevision == oldKey.collectionRevision)
        #expect(newKey.sources == oldKey.sources)
    }

    @Test("Inputs outside the key drop the cached index")
    func removeAllDropsIndex() {
        let cache = LibraryFolderIndexReuseCache()
        let built = index(["/A/one.flac"])
        let token = UUID()
        cache.store(built, for: key(token: token))
        #expect(cache.removeAll() === built)
        #expect(cache.index(for: key(token: token)) == nil)
        #expect(cache.removeAll() == nil)
    }

    @Test("Hierarchical cloud drives do not depend on providerHierarchy")
    func providerHierarchyPolicyDistinguishesPathBasedDrives() {
        for type in [MusicSourceType.dropbox, .baiduPan, .infiniCloud, .smb, .webdav, .local] {
            #expect(!type.usesProviderFolderHierarchy)
        }
        for type in [MusicSourceType.googleDrive, .oneDrive, .aliyunDrive, .pan115, .pan123, .guangya, .pcloud, .drime, .jellyfin, .navidrome, .upnp] {
            #expect(type.usesProviderFolderHierarchy)
        }
    }

    @Test("Dropbox hierarchical folder index keeps case-drifted and unscanned-index songs out of Uncategorized and resolves legacy cased node IDs")
    func dropboxHierarchicalFolderPlacementAndLegacyNodeLookup() throws {
        let source = MusicSource(
            id: "dropbox-1",
            name: "Dropbox",
            type: .dropbox,
            extraConfig: MusicSource.encodeScannedDirectories(["/SharedMusic"], into: nil, type: .dropbox)
        )
        let base = LibraryFolderSourceDescriptor(source: source)
        let staleHierarchy = LibraryFolderProviderHierarchy(
            roots: [LibraryFolderProviderRootDescriptor(path: "/SharedMusic", displayName: "SharedMusic")],
            items: [
                LibraryFolderProviderItemDescriptor(
                    path: "/SharedMusic/Artist",
                    displayName: "Artist",
                    parentPath: "/SharedMusic",
                    isDirectory: true
                ),
            ]
        )
        let songs = [
            Song(id: "s1", title: "One", fileFormat: .flac, filePath: "/SharedMusic/Artist/Album/01.flac", sourceID: "dropbox-1"),
            Song(id: "s2", title: "Two", fileFormat: .flac, filePath: "/sharedmusic/artist/Album/02.flac", sourceID: "dropbox-1"),
        ]
        // Even if a caller attaches an incomplete providerHierarchy to a hierarchical source,
        // songs fall back to LibraryFolderPathPolicy rather than collapsing into Uncategorized.
        for descriptor in [base, base.withProviderHierarchy(staleHierarchy)] {
            let built = LibraryFolderIndexBuilder.build(sources: [descriptor], songs: songs)
            let sourceNode = try #require(built.sourceNode(for: "dropbox-1"))
            let children = built.children(of: sourceNode.id)
            #expect(!children.contains { $0.kind == .uncategorized })
            let legacyAlbumID = LibraryFolderNodeID(
                sourceID: "dropbox-1",
                kind: .folder,
                normalizedRelativePath: "/SharedMusic/Artist/Album"
            )
            let resolvedAlbum = try #require(built.node(withID: legacyAlbumID))
            #expect(resolvedAlbum.id.normalizedRelativePath == "/sharedmusic/artist/album")
            #expect(Set(built.directSongIDs(in: legacyAlbumID)) == ["s1", "s2"])
            #expect(Set(built.songIDs(in: legacyAlbumID, scope: .descendants)) == ["s1", "s2"])
            #expect(built.firstSongIDs(in: legacyAlbumID, limit: 2, where: { _ in true }).count == 2)
            #expect(descriptor.placementNodeID(for: songs[1]) == resolvedAlbum.id)
        }
    }

    @Test("Case-insensitive directory lookup aligns Dropbox incremental parent paths to indexed casing")
    func caseInsensitiveDirectoryLookupAlignsParentPaths() {
        let index = SourceSyncIndex([
            "id:dir-artist": SourceSyncIndexedItem(
                stableKey: "id:dir-artist",
                path: "/SharedMusic/Artist",
                displayName: "Artist",
                parentPath: "/SharedMusic",
                isDirectory: true,
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "id:dir-album": SourceSyncIndexedItem(
                stableKey: "id:dir-album",
                path: "/SharedMusic/Artist/Album",
                displayName: "Album",
                parentPath: "/SharedMusic/Artist",
                isDirectory: true,
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
        ])
        let lookup = SourceSyncCaseInsensitiveDirectoryLookup(index: index, roots: ["/SharedMusic/"])
        #expect(lookup.canonicalPath(for: "/sharedmusic") == "/SharedMusic")
        #expect(lookup.canonicalPath(for: "/sharedmusic/artist/album/") == "/SharedMusic/Artist/Album")
        #expect(lookup.canonicalPath(for: "/sharedmusic/new", fallback: "/SharedMusic/New") == "/SharedMusic/New")
        #expect(lookup.canonicalPath(for: "") == "/")
    }

    @Test("Directory-only provider hierarchy resolves direct-key, mismatch-key, fallback-root, and duplicate-path files")
    func syncBackedProviderHierarchyResolvesFilesWithoutMaterializingAudioRows() throws {
        // 1. Key != path (Navidrome/115 style), plus duplicate path tie-break & dir-beats-file collision.
        let mismatchedSync = SourceSyncIndex([
            "dir-root": SourceSyncIndexedItem(
                stableKey: "dir-root", path: "folder-root", displayName: "Library",
                parentPath: nil, isDirectory: true, size: 0, modifiedDate: nil, revision: nil
            ),
            "dir-sub": SourceSyncIndexedItem(
                stableKey: "dir-sub", path: "folder-sub", displayName: "Albums",
                parentPath: "folder-root", isDirectory: true, size: 0, modifiedDate: nil, revision: nil
            ),
            "dir-shadow": SourceSyncIndexedItem(
                stableKey: "dir-shadow", path: "shared-id", displayName: "Subdir",
                parentPath: "folder-root", isDirectory: true, size: 0, modifiedDate: nil, revision: nil
            ),
            "hierarchy-song:s1": SourceSyncIndexedItem(
                stableKey: "hierarchy-song:s1", path: "/songs/1.flac", displayName: "01.flac",
                parentPath: "folder-sub", isDirectory: false, size: 100, modifiedDate: nil, revision: nil
            ),
            "hierarchy-song:dup-a": SourceSyncIndexedItem(
                stableKey: "hierarchy-song:dup-a", path: "/songs/dup.flac", displayName: "B.flac",
                parentPath: "folder-root", isDirectory: false, size: 100, modifiedDate: nil, revision: nil
            ),
            "hierarchy-song:dup-b": SourceSyncIndexedItem(
                stableKey: "hierarchy-song:dup-b", path: "/songs/dup.flac", displayName: "A.flac",
                parentPath: "folder-sub", isDirectory: false, size: 100, modifiedDate: nil, revision: nil
            ),
            "hierarchy-song:file-shadow": SourceSyncIndexedItem(
                stableKey: "hierarchy-song:file-shadow", path: "shared-id", displayName: "Shadow",
                parentPath: "folder-sub", isDirectory: false, size: 100, modifiedDate: nil, revision: nil
            ),
        ])
        let base = LibraryFolderSourceDescriptor(
            sourceID: "srv", displayName: "Server", scanRoots: ["root"], pathSemantics: .opaque
        )
        let attached = base.attachingProviderHierarchy(
            syncIndex: mismatchedSync, rootDisplayNames: [:], usesIndexedRoots: true
        )
        let hierarchy = try #require(attached.providerHierarchy)
        #expect(hierarchy.items.count == 3)
        #expect(hierarchy.items.allSatisfy { $0.isDirectory })

        let songs = [
            Song(id: "s1", title: "One", fileFormat: .flac, filePath: "/songs/1.flac", sourceID: "srv"),
            Song(id: "s2", title: "Dup", fileFormat: .flac, filePath: "/songs/dup.flac", sourceID: "srv"),
            Song(id: "s3", title: "Shadow", fileFormat: .flac, filePath: "shared-id", sourceID: "srv"),
        ]
        let built = LibraryFolderIndexBuilder.build(sources: [attached], songs: songs)
        let subID = LibraryFolderNodeID(sourceID: "srv", kind: .folder, normalizedRelativePath: "folder-sub")
        let uncatID = LibraryFolderNodeID(sourceID: "srv", kind: .uncategorized, normalizedRelativePath: "")
        #expect(Set(built.directSongIDs(in: subID)) == ["s1", "s2"])
        #expect(built.directSongIDs(in: uncatID) == ["s3"])
        #expect(attached.placementNodeID(for: songs[0]) == subID)
        #expect(attached.placementNodeID(for: songs[1]) == subID)
        #expect(attached.placementNodeID(for: songs[2]) == uncatID)

        // 2. Key == path fast path with fallbackRoot (scanRoots = ["/"], file with parentPath == nil).
        let directSync = SourceSyncIndex([
            "file-at-root": SourceSyncIndexedItem(
                stableKey: "file-at-root", path: "file-at-root", displayName: "Root.flac",
                parentPath: nil, isDirectory: false, size: 100, modifiedDate: nil, revision: nil
            ),
        ])
        let driveBase = LibraryFolderSourceDescriptor(
            sourceID: "drv", displayName: "Drive", scanRoots: ["/"], pathSemantics: .opaque
        )
        let attachedDrive = driveBase.attachingProviderHierarchy(
            syncIndex: directSync, rootDisplayNames: [:], usesIndexedRoots: true
        )
        let rootSong = Song(id: "r1", title: "Root", fileFormat: .flac, filePath: "file-at-root", sourceID: "drv")
        let builtDrive = LibraryFolderIndexBuilder.build(sources: [attachedDrive], songs: [rootSong])
        let rootNodeID = LibraryFolderNodeID(sourceID: "drv", kind: .scanRoot, normalizedRelativePath: "/")
        #expect(builtDrive.directSongIDs(in: rootNodeID) == ["r1"])
        #expect(attachedDrive.placementNodeID(for: rootSong) == rootNodeID)

        // 3. ReuseKey & ProviderHierarchy Hashable equality across independent copies vs file parent changes.
        let copySync = SourceSyncIndex(Dictionary(uniqueKeysWithValues: mismatchedSync.map { ($0, $1) }))
        var mutatedSync = copySync
        mutatedSync["hierarchy-song:s1"] = SourceSyncIndexedItem(
            stableKey: "hierarchy-song:s1", path: "/songs/1.flac", displayName: "01.flac",
            parentPath: "folder-root", isDirectory: false, size: 100, modifiedDate: nil, revision: nil
        )
        let attachedCopy = base.attachingProviderHierarchy(
            syncIndex: copySync, rootDisplayNames: [:], usesIndexedRoots: true
        )
        let attachedMutated = base.attachingProviderHierarchy(
            syncIndex: mutatedSync, rootDisplayNames: [:], usesIndexedRoots: true
        )
        let reuseToken = UUID()
        let keyA = LibraryFolderIndexReuseKey(
            songsRevision: 1, collectionRevision: 1, replacementToken: reuseToken,
            virtualCollectionRevision: 1, hierarchyRevision: 1, sources: [attached]
        )
        let keyCopy = LibraryFolderIndexReuseKey(
            songsRevision: 1, collectionRevision: 1, replacementToken: reuseToken,
            virtualCollectionRevision: 1, hierarchyRevision: 1, sources: [attachedCopy]
        )
        let keyMutated = LibraryFolderIndexReuseKey(
            songsRevision: 1, collectionRevision: 1, replacementToken: reuseToken,
            virtualCollectionRevision: 1, hierarchyRevision: 1, sources: [attachedMutated]
        )
        #expect(keyA == keyCopy)
        #expect(keyA.hashValue == keyCopy.hashValue)
        #expect(keyA != keyMutated)
    }

    /// 日志里的数:别的用例同时也在建小索引,这里用一份比它们都大的来认。
    @Test("Folders of an index count as resident until the index is really gone")
    func residentFoldersFollowTheIndex() {
        let folders = 20_000
        var held: LibraryFolderIndex? = index((0..<folders).map { "/Folder \($0)/track.flac" })
        #expect((held?.nodeCount ?? 0) > folders)
        #expect(LibraryFolderIndexResidency.nodeCount > folders)
        held = nil
        #expect(LibraryFolderIndexResidency.nodeCount < folders)
    }
}
