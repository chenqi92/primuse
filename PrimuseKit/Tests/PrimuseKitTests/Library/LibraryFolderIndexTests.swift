import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library folder path policy")
struct LibraryFolderPathPolicyTests {
    @Test("Native media filenames do not change their containing directory", arguments: [
        "Normal.flac", "Live #1.flac", "Why?.flac", "Live@Home.flac",
        "A%2FB.flac", "A%252FB.flac", "Why%3F.flac", "Live%40Home.flac",
        "100%.flac", "A\\B.flac", "雨夜纸船.flac", " Cafe\u{301}.flac ",
        "Live\n2026.flac", "Live:Studio.flac",
    ])
    func nativeFilenamesKeepTheirDirectory(_ filename: String) {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/"], encoding: .native)
        let placement = policy.placement(for: "/" + filename)
        #expect(placement.category == .folder)
        #expect(placement.normalizedFolderPath == "/")
        #expect(placement.folderComponents.isEmpty)
    }

    @Test("Native directory names preserve literal escapes, separators, and whitespace")
    func nativeDirectoryNamesAreNotURLDecoded() {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/"], encoding: .native)
        for name in ["Live @Home #1?", "A%2FB", "A%252FB", "A\\B", "%2e%2e", "  Music  ", "Cafe\u{301}"] {
            let placement = policy.placement(for: "/\(name)/song.flac")
            #expect(placement.category == .folder)
            #expect(placement.folderComponents == [name.precomposedStringWithCanonicalMapping])
        }
        #expect(policy.placement(for: "Music:Live/song.flac").folderComponents == ["Music:Live"])
        let scoped = LibraryFolderPathPolicy(scanRoots: ["/Music #1?/A%2FB"], encoding: .native)
        #expect(scoped.placement(for: "/Music #1?/A%2FB/Live/song.flac").folderComponents == ["Live"])
        #expect(scoped.placement(for: "/Music #1?/A/B/song.flac").category == .other)
    }

    @Test("Native paths still reject real external locations and parent traversal")
    func nativePathsKeepExternalLocationBoundaries() {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/"], encoding: .native)
        for path in [
            "https://user:password@example.test/Music/song.flac?signature=secret",
            "smb://user:password@nas.local/share/song.flac",
            "file:///Users/alice/Music/song.flac", "\\\\nas.local\\Music\\song.flac",
            "C:\\Users\\alice\\Music\\song.flac", "/Music/../private/song.flac",
            "/Users/alice/Library/Caches/Primuse/song.flac", "/private/var/folders/cache/song.flac",
            "/bad\u{0}/song.flac",
        ] {
            #expect(policy.placement(for: path).category == .other)
        }
        #expect(policy.placement(for: "/Music/user@example.test/song.flac").category == .folder)
        #expect(LibraryFolderPathPolicy(scanRoots: ["/"], semantics: .opaque, encoding: .native)
            .placement(for: "/not/a/folder/song.flac").category == .uncategorized)
    }

    @Test("File connectors use native paths without changing opaque or encoded providers", arguments: [
        MusicSourceType.local, .smb, .webdav, .sftp, .ftp, .s3, .synology, .baiduPan, .dropbox,
    ])
    func fileConnectorDescriptorsUseNativePaths(_ type: MusicSourceType) {
        let source = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "source", name: "Music", type: type,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: type)
        ))
        #expect(source.pathEncoding == .native)
        #expect(source.placementNodeID(for: testSong(id: "song", path: "/Live #1?@%2F.flac", sourceID: "source"))
            == LibraryFolderNodeID(sourceID: "source", kind: .scanRoot, normalizedRelativePath: "/"))
        #expect(source.withProviderHierarchy(LibraryFolderProviderHierarchy(roots: [], items: [])).pathEncoding == .native)
        #expect(LibraryFolderSourceDescriptor(source: MusicSource(id: "nfs", name: "NFS", type: .nfs)).pathEncoding == .legacyNormalized)
    }

    @Test("Normalizes separators, dot segments, percent encoding, Unicode, and case")
    func normalizesPathRepresentations() throws {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/Music/Café/"])

        let encoded = policy.placement(
            for: "/MUSIC/Cafe%CC%81//./Live/song.flac"
        )
        #expect(encoded.category == .folder)
        #expect(encoded.scanRoot?.normalizedPath == "/Music/Café")
        #expect(encoded.scanRoot?.identityPath == "/music/café")
        #expect(encoded.folderComponents == ["Live"])
        #expect(encoded.normalizedFolderPath == "/Music/Café/Live")
        #expect(encoded.identityFolderPath == "/music/café/live")

        let backslashes = policy.placement(
            for: "\\music\\café\\Studio\\song.flac"
        )
        #expect(backslashes.category == .folder)
        #expect(backslashes.folderComponents == ["Studio"])
    }

    @Test("Rejects raw and encoded traversal plus component-prefix escapes")
    func rejectsOutsideRootPaths() {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/Music"])
        let rejected = [
            "/Music/../private/song.flac",
            "/Music/%2e%2e/private/song.flac",
            "/Music/%252e%252e/private/song.flac",
            "/Music-old/Album/song.flac",
            "../Music/song.flac",
        ]

        for path in rejected {
            #expect(policy.placement(for: path).category == .other)
        }
        #expect(policy.placement(for: "/Music/Album/track.flac").category == .folder)
    }

    @Test("Nested scan roots use the most specific stable root")
    func prefersMostSpecificRoot() {
        let policy = LibraryFolderPathPolicy(scanRoots: [
            "/Music",
            "/Music/Live",
            "/MUSIC/LIVE/",
        ])
        let placement = policy.placement(for: "/music/live/Concert/song.flac")

        #expect(policy.scanRoots.count == 2)
        #expect(placement.scanRoot?.normalizedPath == "/Music/Live")
        #expect(placement.folderComponents == ["Concert"])
        #expect(placement.identityFolderPath == "/music/live/concert")
    }

    @Test("Credentials, signed URLs, UNC locations, and cache paths never become labels")
    func rejectsSensitiveLocations() throws {
        let policy = LibraryFolderPathPolicy(scanRoots: ["/"])
        let rejected = [
            "https://user:password@example.test/Music/song.flac?X-Amz-Signature=secret",
            "smb://user:password@nas.local/share/song.flac",
            "file:///Users/alice/Music/song.flac",
            "\\\\nas.local\\private\\song.flac",
            "/Users/alice/Library/Caches/Primuse/audio/song.flac",
            "/Users/alice/Library/Application Support/Primuse/audio/song.flac",
            "/private/var/folders/ab/cache/song.flac",
            "/Music/user@example.test/song.flac",
        ]

        for path in rejected {
            #expect(policy.placement(for: path).category == .other)
        }

        let source = LibraryFolderSourceDescriptor(
            sourceID: "secure",
            displayName: "NAS",
            scanRoots: ["/"],
            pathSemantics: .hierarchical
        )
        let songs = rejected.enumerated().map { index, path in
            testSong(id: "unsafe-\(index)", path: path, sourceID: "secure")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "secure"))
        let children = index.children(of: sourceNode.id)
        let other = try #require(children.first { $0.kind == .other })

        #expect(other.directSongCount == rejected.count)
        #expect(other.displayName == nil)
        #expect(children.compactMap(\.displayName).allSatisfy {
            !$0.contains("user") && !$0.contains("password") && !$0.contains("Signature")
        })

        #expect(policy.placement(for: "/Users/alice/Music/song.flac").category == .other)
    }

    @Test("Source labels never echo credentialed endpoints")
    func sanitizesSourceDisplayNames() {
        let credentialed = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "credentialed",
            name: "smb://user:password@nas.local/Music",
            type: .smb
        ))
        let encodedURL = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "signed",
            name: "https%3A%2F%2Fexample.test%2Fmusic%3Fsignature%3Dsecret",
            type: .webdav
        ))
        let ordinary = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "ordinary",
            name: "Home NAS",
            type: .smb
        ))
        let absoluteLocal = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "absolute-local",
            name: "/Users/alice/Music",
            type: .local
        ))
        let windowsLocal = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "windows-local",
            name: "C:\\Users\\alice\\Music",
            type: .smb
        ))
        let relativeDisplayName = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "relative-name",
            name: "XY/ZW Archive",
            type: .smb
        ))

        #expect(credentialed.displayName == MusicSourceType.smb.displayName)
        #expect(encodedURL.displayName == MusicSourceType.webdav.displayName)
        #expect(ordinary.displayName == "Home NAS")
        #expect(absoluteLocal.displayName == MusicSourceType.local.displayName)
        #expect(windowsLocal.displayName == MusicSourceType.smb.displayName)
        #expect(relativeDisplayName.displayName == "XY/ZW Archive")
    }

    @Test("Missing directories and opaque provider paths stay uncategorized")
    func keepsMissingHierarchyUncategorized() {
        let noRoots = LibraryFolderPathPolicy(scanRoots: [])
        let opaque = LibraryFolderPathPolicy(
            scanRoots: ["/fake/root"],
            semantics: .opaque
        )

        #expect(noRoots.placement(for: "/Music/Album/song.flac").category == .uncategorized)
        #expect(noRoots.placement(for: "").category == .uncategorized)
        #expect(opaque.placement(for: "/media/items/opaque-id.m4a").category == .uncategorized)
        #expect(opaque.scanRoots.isEmpty)

        let emptyRootSentinel = LibraryFolderPathPolicy(scanRoots: [""])
        let rootPlacement = emptyRootSentinel.placement(for: "Album/song.flac")
        #expect(emptyRootSentinel.scanRoots.first?.normalizedPath == "/")
        #expect(rootPlacement.folderComponents == ["Album"])
    }
}

@Suite("Immutable library folder index")
struct LibraryFolderIndexTests {
    @Test("One iCloud folder keeps all 211 tracks together after rebuilding the index")
    func rebuildsOneNativeDirectoryWithoutSplittingSongs() throws {
        let source = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "icloud", name: "Music", type: .local, extraConfig: "[\"/\"]"
        ))
        let filenames = (0..<206).map { "track-\($0).flac" }
            + ["Live #1.flac", "Why?.flac", "Live@Home.flac", "A%2FB.flac", "A\\B.flac"]
        let songs = filenames.enumerated().map {
            testSong(id: "song-\($0.offset)", path: "/" + $0.element, sourceID: "icloud")
        }
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "icloud"))
        let root = try #require(index.children(of: sourceNode.id).first)
        #expect(index.children(of: sourceNode.id).map(\.kind) == [.scanRoot])
        #expect(root.id == LibraryFolderNodeID(sourceID: "icloud", kind: .scanRoot, normalizedRelativePath: "/"))
        #expect(root.directSongCount == 211)
        #expect(root.displayName == "Music")
        #expect(index.children(of: root.id).isEmpty)
        #expect(LibraryFolderBrowsePolicy.displayedChildren(in: index, of: sourceNode.id).isEmpty)
        #expect(Set(LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: sourceNode.id)) == Set(songs.map(\.id)))
        for song in songs { #expect(source.placementNodeID(for: song) == root.id) }
        let updated = index.replacingSource(source, songs: Array(songs.dropLast()))
        #expect(updated.node(withID: root.id)?.directSongCount == 210)
        #expect(updated.directSongIDs(in: root.id) == songs.dropLast().map(\.id))
    }

    @Test("A folder lists its songs in track order, subfolders after their parent")
    func foldersKeepTrackOrder() throws {
        let source = LibraryFolderSourceDescriptor(sourceID: "local", displayName: "Music", scanRoots: ["/"], pathSemantics: .hierarchical, pathEncoding: .native)
        var tagged = testSong(id: "tagged-2", title: "Apple", path: "/Album/x.flac", sourceID: "local")
        tagged.trackNumber = 2
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [
            testSong(id: "track-10", title: "Aardvark", path: "/Album/10 Aardvark.flac", sourceID: "local"),
            tagged,
            testSong(id: "track-1", title: "Zulu", path: "/Album/01 Zulu.flac", sourceID: "local"),
            testSong(id: "cd2-1", title: "Beta", path: "/Album/CD2/01 Beta.flac", sourceID: "local"),
        ])
        let sourceNode = try #require(index.sourceNode(for: "local"))
        let root = try #require(LibraryFolderBrowsePolicy.collapsedScanRoot(in: index, for: sourceNode.id))
        let album = try #require(index.children(of: root.id).first)
        #expect(index.directSongIDs(in: album.id) == ["track-1", "tagged-2", "track-10"])
        #expect(LibraryFolderBrowsePolicy.trackOrderedSongIDs(
            in: album.id, scope: .descendants, index: index, isVisible: { $0 != "tagged-2" }
        ) == ["track-1", "track-10", "cd2-1"])
    }

    @Test("A book's range folders sort by their numbers and its chapters read as on the shelf")
    func bookFoldersSortNaturallyAndChaptersFollowShelf() throws {
        let source = LibraryFolderSourceDescriptor(sourceID: "nas", displayName: "NAS", scanRoots: ["/"], pathSemantics: .hierarchical, pathEncoding: .native)
        var late = testSong(id: "late", title: "南岸灯塔", path: "/书/1-50/02 南岸灯塔.mp3", sourceID: "nas")
        late.trackNumber = 1
        var early = testSong(id: "early", title: "青石小镇", path: "/书/1-50/01 青石小镇.mp3", sourceID: "nas")
        early.trackNumber = 1
        let songs = [
            late, early,
            testSong(id: "r101", title: "第101集", path: "/书/101-150/01 第101集.mp3", sourceID: "nas"),
            testSong(id: "r51", title: "第51集", path: "/书/51-100/01 第51集.mp3", sourceID: "nas"),
        ]
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs, spokenWordSongIDs: Set(songs.map(\.id)))
        let sourceNode = try #require(index.sourceNode(for: "nas"))
        let root = try #require(LibraryFolderBrowsePolicy.collapsedScanRoot(in: index, for: sourceNode.id))
        let book = try #require(index.children(of: root.id).first)
        #expect(index.children(of: book.id).map(\.displayName) == ["1-50", "51-100", "101-150"])
        let first = try #require(index.children(of: book.id).first)
        // Two chapters share track 1: the shelf orders them by file name, so the folder does too.
        #expect(index.directSongIDs(in: first.id) == ["early", "late"])
    }

    @Test("Flattened source pages keep real folders and unresolved songs accessible")
    func projectsSingleRootWithoutChangingMembership() throws {
        let source = LibraryFolderSourceDescriptor(sourceID: "local", displayName: "Music", scanRoots: ["/"], pathSemantics: .hierarchical, pathEncoding: .native)
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [
            testSong(id: "root", path: "/root.flac", sourceID: "local"),
            testSong(id: "nested", path: "/Album/song.flac", sourceID: "local"),
            testSong(id: "unknown", path: "", sourceID: "local"),
            testSong(id: "outside", path: "../song.flac", sourceID: "local"),
        ])
        let sourceNode = try #require(index.sourceNode(for: "local"))
        let root = try #require(LibraryFolderBrowsePolicy.collapsedScanRoot(in: index, for: sourceNode.id))
        let folders = LibraryFolderBrowsePolicy.displayedChildren(in: index, of: sourceNode.id)
        #expect(folders.map(\.displayName) == ["Album"])
        #expect(Set(LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: sourceNode.id)) == ["root", "unknown", "outside"])
        #expect(index.songIDs(in: root.id, scope: .descendants) == ["root", "nested"])
        #expect(index.node(withID: root.id) != nil)
        #expect(folders.first?.parentID == root.id)
        #expect(index.sourceNode(for: "local")?.descendantSongCount == 4)
        for songID in ["root", "unknown", "outside"] {
            #expect(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: songID, in: index) == sourceNode.id)
        }
        #expect(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: "nested", in: index) == folders.first?.id)
        #expect(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: "removed", in: index) == nil)
    }

    @Test("Multiple roots and virtual playlists retain their distinct navigation and membership")
    func keepsDistinctRootsAndVirtualCollections() throws {
        let source = LibraryFolderSourceDescriptor(sourceID: "local", displayName: "Music", scanRoots: ["/One", "/Two"], pathSemantics: .hierarchical, pathEncoding: .native)
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [
            testSong(id: "one", path: "/One/song.flac", sourceID: "local"),
            testSong(id: "two", path: "/Two/song.flac", sourceID: "local"),
            testSong(id: "unknown", path: "", sourceID: "local"),
        ])
        let sourceNode = try #require(index.sourceNode(for: "local"))
        #expect(LibraryFolderBrowsePolicy.collapsedScanRoot(in: index, for: sourceNode.id) == nil)
        #expect(LibraryFolderBrowsePolicy.displayedChildren(in: index, of: sourceNode.id).map(\.displayName) == ["One", "Two"])
        #expect(LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: sourceNode.id) == ["unknown"])
        for songID in ["one", "two"] {
            let target = try #require(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: songID, in: index))
            #expect(target.kind == .scanRoot)
            #expect(LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: target) == [songID])
        }
        let virtual = LibraryFolderIndexBuilder.build(sources: [source], songs: [testSong(id: "one", path: "opaque", sourceID: "local")], virtualCollections: [
            LibraryFolderVirtualCollectionDescriptor(sourceID: "local", identity: "all", displayName: "Songs", kind: .librarySongs, songIDs: ["one"]),
            LibraryFolderVirtualCollectionDescriptor(sourceID: "local", identity: "favorites", displayName: "Favorites", kind: .playlist, songIDs: ["one"]),
        ])
        #expect(LibraryFolderBrowsePolicy.displayedChildren(in: virtual, of: sourceNode.id).count == 2)
        #expect(LibraryFolderBrowsePolicy.displayedSongIDs(in: virtual, of: sourceNode.id).isEmpty)
        let virtualTarget = try #require(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: "one", in: virtual))
        #expect(virtual.node(withID: virtualTarget)?.displayName == "Songs")
        #expect(LibraryFolderBrowsePolicy.displayedSongIDs(in: virtual, of: virtualTarget) == ["one"])
    }

    @Test("Song location retains source identity and resolves a nested track beyond the inline preview")
    func locatesNestedSongsByIdentity() throws {
        let sources = ["a", "b"].map {
            LibraryFolderSourceDescriptor(sourceID: $0, displayName: "Music", scanRoots: ["/Music"],
                                          pathSemantics: .hierarchical, pathEncoding: .native)
        }
        let songs = sources.flatMap { source in
            (0..<400).map { offset in
                var song = testSong(id: "\(source.sourceID)-\(offset)", title: "Same Song",
                                    path: "/Music/Artist/Album/\(offset).flac", sourceID: source.sourceID)
                song.trackNumber = offset + 1
                return song
            }
        }
        let index = LibraryFolderIndexBuilder.build(sources: sources, songs: songs)
        for source in sources {
            let songID = "\(source.sourceID)-399"
            let target = try #require(LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: songID, in: index))
            #expect(target.sourceID == source.sourceID)
            #expect(target.kind == .folder)
            let displayedIDs = LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: target)
            #expect(displayedIDs.count == 400)
            #expect(displayedIDs.firstIndex(of: songID) == 399)
        }
    }

    @Test("Displayed songs and folder playback share a deterministic disc, track and title order")
    func ordersFolderSongsConsistently() {
        var second = testSong(id: "second", title: "B", path: "/B.flac", sourceID: "local")
        second.trackNumber = 2
        var first = testSong(id: "first", title: "A", path: "/A.flac", sourceID: "local")
        first.trackNumber = 1
        var nextDisc = first
        nextDisc.id = "next-disc"
        nextDisc.discNumber = 2
        let duplicateA = testSong(id: "tie-a", title: "Same", path: "/same.flac", sourceID: "local")
        var duplicateB = duplicateA
        duplicateB.id = "tie-b"
        duplicateB.trackNumber = 0
        let songs = [second, duplicateB, nextDisc, duplicateA, first]
        let order = LibraryFolderBrowsePolicy.sortedSongs(songs).map(\.id)
        // Same rule as the album page: songs without a track number follow the numbered ones.
        #expect(order == ["first", "second", "tie-a", "tie-b", "next-disc"])
        #expect(LibraryFolderBrowsePolicy.sortedSongs(Array(songs.reversed())).map(\.id) == order)
    }

    @Test("Supports multiple roots, root files, duplicate names, and safe fallbacks")
    func buildsMultipleScanRoots() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "nas",
            displayName: "Home NAS",
            scanRoots: ["/volume1/Music", "/volume2/Music"],
            pathSemantics: .hierarchical
        )
        let songs = [
            testSong(id: "root-1", title: "Same", path: "/volume1/Music/root.flac", sourceID: "nas"),
            testSong(id: "root-2", title: "Same", path: "/volume2/Music/root.flac", sourceID: "nas"),
            testSong(id: "live-1", title: "Same", path: "/volume1/Music/Live/song.flac", sourceID: "nas"),
            testSong(id: "live-2", title: "Same", path: "/volume2/Music/Live/song.flac", sourceID: "nas"),
            testSong(id: "live-1-copy", title: "Same", path: "/volume1/Music/Live/copy.flac", sourceID: "nas"),
            testSong(id: "outside", path: "/volume3/Music/private.flac", sourceID: "nas"),
            testSong(id: "missing", path: "", sourceID: "nas"),
        ]

        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "nas"))
        let sourceChildren = index.children(of: sourceNode.id)
        let roots = sourceChildren.filter { $0.kind == .scanRoot }
        let root1 = try #require(roots.first {
            $0.id.normalizedRelativePath == "/volume1/music"
        })
        let root2 = try #require(roots.first {
            $0.id.normalizedRelativePath == "/volume2/music"
        })
        let live1 = try #require(index.children(of: root1.id).first {
            $0.displayName == "Live"
        })
        let live2 = try #require(index.children(of: root2.id).first {
            $0.displayName == "Live"
        })

        #expect(index.songCount == 7)
        #expect(sourceNode.descendantSongCount == 7)
        #expect(roots.count == 2)
        #expect(roots.map(\.displayName) == ["Music", "Music"])
        #expect(root1.id != root2.id)
        #expect(live1.id != live2.id)
        #expect(live1.displayName == live2.displayName)
        #expect(index.directSongIDs(in: root1.id) == ["root-1"])
        #expect(index.directSongIDs(in: root2.id) == ["root-2"])
        #expect(Set(index.directSongIDs(in: live1.id)) == ["live-1", "live-1-copy"])
        #expect(sourceChildren.contains { $0.kind == .other && $0.directSongCount == 1 })
        #expect(sourceChildren.contains { $0.kind == .uncategorized && $0.directSongCount == 1 })

        let ordered = index.orderedSongIDs(
            in: live1.id,
            scope: .direct,
            orderedBy: ["root-2", "live-1-copy", "live-2", "live-1", "root-1"]
        )
        #expect(ordered == ["live-1-copy", "live-1"])
    }

    @Test("Expands only requested nodes and materializes descendant scopes on demand")
    func queriesDeepHierarchyLazily() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "local",
            displayName: "Local",
            scanRoots: ["/"],
            pathSemantics: .hierarchical
        )
        let songs = [
            testSong(id: "root", path: "/root.flac", sourceID: "local"),
            testSong(id: "peer", path: "/A/B/peer.flac", sourceID: "local"),
            testSong(id: "deep", path: "/A/B/C/deep.flac", sourceID: "local"),
        ]
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "local"))
        let root = try #require(index.children(of: sourceNode.id).first {
            $0.kind == .scanRoot
        })
        let a = try #require(index.children(of: root.id).first { $0.displayName == "A" })
        let b = try #require(index.children(of: a.id).first { $0.displayName == "B" })
        let c = try #require(index.children(of: b.id).first { $0.displayName == "C" })

        #expect(index.directSongIDs(in: root.id) == ["root"])
        #expect(index.children(of: root.id).map(\.displayName) == ["A"])
        #expect(a.directSongCount == 0)
        #expect(a.descendantSongCount == 2)
        #expect(b.directSongCount == 1)
        #expect(b.descendantSongCount == 2)
        #expect(c.directSongCount == 1)
        #expect(index.songIDs(in: b.id, scope: .direct) == ["peer"])
        #expect(Set(index.songIDs(in: b.id, scope: .descendants)) == ["peer", "deep"])
        #expect(index.orderedSongIDs(
            in: b.id,
            scope: .descendants,
            orderedBy: ["deep", "root", "peer"]
        ) == ["deep", "peer"])
    }

    @Test("Source details skip the source wrapper and queues stay in the visible folder")
    func appliesFolderBrowseScopes() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "nas",
            displayName: "NAS",
            scanRoots: ["/Music"],
            pathSemantics: .hierarchical
        )
        let index = LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: [
                testSong(id: "root", path: "/Music/root.flac", sourceID: "nas"),
                testSong(id: "album", path: "/Music/Album/album.flac", sourceID: "nas"),
                testSong(id: "disc", path: "/Music/Album/Disc/disc.flac", sourceID: "nas"),
            ]
        )
        let libraryRoot = try #require(LibraryFolderBrowsePolicy.rootNodes(
            in: index,
            sourceID: nil
        ).first)
        let sourceDetailRoot = LibraryFolderBrowsePolicy.rootNodes(
            in: index,
            sourceID: "nas"
        )
        let scanRoot = try #require(sourceDetailRoot.first)
        let album = try #require(index.children(of: scanRoot.id).first)
        let order = ["disc", "root", "album"]

        #expect(libraryRoot.kind == .source)
        #expect(sourceDetailRoot.map(\.kind) == [.scanRoot])
        #expect(LibraryFolderBrowsePolicy.visibleSongIDs(
            in: scanRoot.id,
            index: index,
            orderedBy: order
        ) == ["root"])
        #expect(LibraryFolderBrowsePolicy.visibleSongIDs(
            in: album.id,
            index: index,
            orderedBy: order
        ) == ["album"])
        #expect(LibraryFolderBrowsePolicy.actionSongIDs(
            in: album.id,
            index: index,
            orderedBy: order
        ) == ["disc", "album"])

        let currentNodeID = index.nodeID(containingSongID: "album")
        #expect(source.placementNodeID(for: testSong(
            id: "album",
            path: "/Music/Album/renamed.flac",
            sourceID: "nas"
        )) == currentNodeID)
        #expect(source.placementNodeID(for: testSong(
            id: "album",
            path: "/Music/Moved/album.flac",
            sourceID: "nas"
        )) != currentNodeID)
    }

    @Test("Other node actions include every out-of-root song in library order")
    func selectsAllSongsInOtherNode() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "hierarchical",
            displayName: "Hierarchical",
            scanRoots: ["/Music"],
            pathSemantics: .hierarchical
        )
        let songs = (0..<82).map { index in
            testSong(
                id: "other-\(index)",
                path: "/Outside/track-\(index).flac",
                sourceID: "hierarchical"
            )
        }
        let folderIndex = LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: songs
        )
        let other = try #require(folderIndex.sourceNode(for: "hierarchical").flatMap {
            folderIndex.children(of: $0.id).first { $0.kind == .other }
        })
        let order = songs.map(\.id).reversed()

        #expect(other.descendantSongCount == 82)
        #expect(LibraryFolderBrowsePolicy.actionSongIDs(
            in: other.id,
            index: folderIndex,
            orderedBy: Array(order)
        ) == Array(order))
    }

    @Test("Provider item IDs and stream URLs do not fabricate media-server folders")
    func keepsVirtualSourcesUncategorized() throws {
        let sourceTypes: [MusicSourceType] = [
            .appleMusic, .appleMusicLibrary, .upnp,
            .jellyfin, .navidrome, .fnMusic, .daoliyu, .audiobookshelf, .tingReader,
            .aliyunDrive, .googleDrive, .oneDrive,
            .drime, .pan115, .pan123, .guangya,
        ]
        let sources = sourceTypes.enumerated().map { index, type in
            LibraryFolderSourceDescriptor(source: MusicSource(
                id: "opaque-\(index)",
                name: type.rawValue,
                type: type,
                extraConfig: MusicSource.encodeScannedDirectories(
                    ["/fake/root"],
                    into: nil,
                    type: type
                )
            ))
        }
        let paths = [
            "1234567890",
            "persistent-item-id",
            "http://server.local/media/song.flac?token=secret",
            "/media/items/item-id.m4a",
            "/subsonic/tracks/item-id.flac",
            "/fnmusic/tracks/item-id.flac",
            "/daoliyu/tracks/item-id.flac",
            "/audiobookshelf/items/li_abc/files/1234.m4b",
            "/tingreader/books/book-1/chapters/chapter-1.mp3",
            "aliyun-file-id",
            "google-drive-file-id",
            "onedrive-item-id",
            "drime-file-id",
            "115-pick-code",
            "123-file-id",
            "guangya-file-id",
        ]
        let songs = sources.enumerated().map { index, source in
            testSong(
                id: "song-\(index)",
                path: paths[index],
                sourceID: source.sourceID
            )
        }

        #expect(sources.allSatisfy { $0.pathSemantics == .opaque })
        let index = LibraryFolderIndexBuilder.build(sources: sources, songs: songs)
        for source in sources {
            let sourceNode = try #require(index.sourceNode(for: source.sourceID))
            let children = index.children(of: sourceNode.id)
            #expect(children.count == 1)
            #expect(children.first?.kind == .uncategorized)
            #expect(children.first?.displayName == nil)
            #expect(children.first?.directSongCount == 1)
        }

        let smb = LibraryFolderSourceDescriptor(source: MusicSource(
            id: "smb",
            name: "SMB",
            type: .smb,
            extraConfig: MusicSource.encodeScannedDirectories(
                ["/Music"],
                into: nil,
                type: .smb
            )
        ))
        #expect(smb.pathSemantics == .hierarchical)
        #expect(smb.scanRoots == ["/Music"])

        for type in [MusicSourceType.baiduPan, .dropbox] {
            let source = LibraryFolderSourceDescriptor(source: MusicSource(
                id: type.rawValue,
                name: type.rawValue,
                type: type,
                extraConfig: MusicSource.encodeScannedDirectories(
                    ["/Music"],
                    into: nil,
                    type: type
                )
            ))
            #expect(source.pathSemantics == .hierarchical)
        }
    }

    @Test("Cloud item IDs keep stable identity while folders show provider names")
    func buildsProviderHierarchyWithoutDisplayingIDs() throws {
        let rootID = "01J8Q4YK2V5J45R7H3QZ9T6A1B"
        let artistID = "01J8Q4YK7X9N8M6C5B4V3Z2A1S"
        let albumID = "01J8Q4YKALBUM0000000000001"
        let hierarchy = LibraryFolderProviderHierarchy(
            roots: [
                LibraryFolderProviderRootDescriptor(
                    path: rootID,
                    displayName: "云端音乐"
                ),
            ],
            items: [
                LibraryFolderProviderItemDescriptor(
                    path: artistID,
                    displayName: "陈试声",
                    parentPath: rootID,
                    isDirectory: true
                ),
                LibraryFolderProviderItemDescriptor(
                    path: albumID,
                    displayName: "某张专辑",
                    parentPath: artistID,
                    isDirectory: true
                ),
                LibraryFolderProviderItemDescriptor(
                    path: "file-in-album",
                    displayName: "某首歌.flac",
                    parentPath: albumID,
                    isDirectory: false
                ),
                LibraryFolderProviderItemDescriptor(
                    path: "file-at-root",
                    displayName: "root.flac",
                    parentPath: rootID,
                    isDirectory: false
                ),
            ]
        )
        let source = LibraryFolderSourceDescriptor(
            sourceID: "onedrive",
            displayName: "OneDrive",
            scanRoots: [rootID],
            pathSemantics: .opaque,
            providerHierarchy: hierarchy
        )
        let songs = [
            testSong(id: "album-song", path: "file-in-album", sourceID: "onedrive"),
            testSong(id: "root-song", path: "file-at-root", sourceID: "onedrive"),
            testSong(id: "legacy-song", path: "legacy-file-id", sourceID: "onedrive"),
        ]

        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "onedrive"))
        let sourceChildren = index.children(of: sourceNode.id)
        let root = try #require(sourceChildren.first { $0.kind == .scanRoot })
        let uncategorized = try #require(sourceChildren.first {
            $0.kind == .uncategorized
        })
        let artist = try #require(index.children(of: root.id).first {
            $0.displayName == "陈试声"
        })
        let album = try #require(index.children(of: artist.id).first {
            $0.displayName == "某张专辑"
        })

        #expect(root.displayName == "云端音乐")
        #expect(root.displayName != rootID)
        #expect(index.directSongIDs(in: root.id) == ["root-song"])
        #expect(index.directSongIDs(in: album.id) == ["album-song"])
        #expect(index.directSongIDs(in: uncategorized.id) == ["legacy-song"])
        #expect(source.placementNodeID(for: songs[0]) == album.id)
    }

    @Test("Several opaque scan roots resolve only when listings report the caller's root identifier")
    func resolvesSeveralOpaqueScanRootsByCallerIdentifier() throws {
        // 用户在网盘里挨个挑了两个文件夹当扫描根。多根场景没有唯一的根别名
        // 可以兜底,所以目录列举回填的 parentPath 必须就是调用方用来定位那个
        // 目录的标识 —— 光鸭的根在服务端没有 ID(列表接口不传 parentId 即为
        // 根),一旦回填成空串就和扫描根对不上,整棵树散成未分类。
        let hierarchy = LibraryFolderProviderHierarchy(
            roots: [
                LibraryFolderProviderRootDescriptor(path: "0", displayName: "整盘"),
                LibraryFolderProviderRootDescriptor(path: "folder-b", displayName: "日语"),
            ],
            items: [
                LibraryFolderProviderItemDescriptor(
                    path: "album-a",
                    displayName: "某张专辑",
                    parentPath: "0",
                    isDirectory: true
                ),
                LibraryFolderProviderItemDescriptor(
                    path: "song-in-album",
                    displayName: "某首歌.flac",
                    parentPath: "album-a",
                    isDirectory: false
                ),
                LibraryFolderProviderItemDescriptor(
                    path: "song-in-b",
                    displayName: "ためしの歌.flac",
                    parentPath: "folder-b",
                    isDirectory: false
                ),
            ]
        )
        let source = LibraryFolderSourceDescriptor(
            sourceID: "guangya",
            displayName: "光鸭云盘",
            scanRoots: ["0", "folder-b"],
            pathSemantics: .opaque,
            providerHierarchy: hierarchy
        )
        let songs = [
            testSong(id: "album-song", path: "song-in-album", sourceID: "guangya"),
            testSong(id: "b-song", path: "song-in-b", sourceID: "guangya"),
        ]

        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let sourceNode = try #require(index.sourceNode(for: "guangya"))
        let roots = index.children(of: sourceNode.id).filter { $0.kind == .scanRoot }
        #expect(roots.count == 2)
        let album = try #require(
            roots
                .flatMap { index.children(of: $0.id) }
                .first { $0.displayName == "某张专辑" }
        )
        #expect(index.directSongIDs(in: album.id) == ["album-song"])
        let japanese = try #require(roots.first { $0.displayName == "日语" })
        #expect(index.directSongIDs(in: japanese.id) == ["b-song"])
        #expect(!index.children(of: sourceNode.id).contains { $0.kind == .uncategorized })
    }

    @Test("Opaque listings that drop the caller's root identifier fall out of the tree")
    func opaqueListingsLosingRootIdentifierBecomeUncategorized() throws {
        // 同一棵树,只把根下那一行的 parentPath 换成空串 —— 这正是「歌都在,
        // 却没有文件夹」的形状,用它钉住连接器回填 parentPath 的契约。
        let source = LibraryFolderSourceDescriptor(
            sourceID: "guangya",
            displayName: "光鸭云盘",
            scanRoots: ["0", "folder-b"],
            pathSemantics: .opaque,
            providerHierarchy: LibraryFolderProviderHierarchy(
                roots: [
                    LibraryFolderProviderRootDescriptor(path: "0", displayName: "整盘"),
                    LibraryFolderProviderRootDescriptor(path: "folder-b", displayName: "日语"),
                ],
                items: [
                    LibraryFolderProviderItemDescriptor(
                        path: "album-a",
                        displayName: "某张专辑",
                        parentPath: "",
                        isDirectory: true
                    ),
                    LibraryFolderProviderItemDescriptor(
                        path: "song-in-album",
                        displayName: "某首歌.flac",
                        parentPath: "album-a",
                        isDirectory: false
                    ),
                ]
            )
        )
        let song = testSong(id: "album-song", path: "song-in-album", sourceID: "guangya")

        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [song])
        let sourceNode = try #require(index.sourceNode(for: "guangya"))
        let uncategorized = try #require(
            index.children(of: sourceNode.id).first { $0.kind == .uncategorized }
        )
        #expect(index.directSongIDs(in: uncategorized.id) == ["album-song"])
    }

    @Test("Provider root aliases attach scanned children without exposing root IDs")
    func resolvesProviderRootAlias() throws {
        let source = LibraryFolderSourceDescriptor(
            sourceID: "google",
            displayName: "Google Drive",
            scanRoots: ["/"],
            pathSemantics: .opaque,
            providerHierarchy: LibraryFolderProviderHierarchy(
                roots: [
                    LibraryFolderProviderRootDescriptor(
                        path: "/",
                        displayName: nil
                    ),
                ],
                items: [
                    LibraryFolderProviderItemDescriptor(
                        path: "provider-folder-id",
                        displayName: "音乐",
                        parentPath: "actual-root-id",
                        isDirectory: true
                    ),
                    LibraryFolderProviderItemDescriptor(
                        path: "provider-file-id",
                        displayName: "song.flac",
                        parentPath: "provider-folder-id",
                        isDirectory: false
                    ),
                ]
            )
        )
        let song = testSong(
            id: "song",
            path: "provider-file-id",
            sourceID: "google"
        )

        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [song])
        let root = try #require(index.sourceNode(for: "google").flatMap {
            index.children(of: $0.id).first { $0.kind == .scanRoot }
        })
        let folder = try #require(index.children(of: root.id).first)

        #expect(root.displayName == nil)
        #expect(folder.displayName == "音乐")
        #expect(index.directSongIDs(in: folder.id) == ["song"])
    }

    @Test("Apple Music mirrors form stable multi-membership collection nodes")
    func buildsAppleMusicPlaylistHierarchy() throws {
        let sourceID = AppleMusicLibraryIdentity.sourceID
        let source = LibraryFolderSourceDescriptor(
            sourceID: sourceID,
            displayName: "Apple Music",
            scanRoots: [],
            pathSemantics: .opaque
        )
        let songs = [
            testSong(id: "a", path: "i.a", sourceID: sourceID),
            testSong(id: "b", path: "i.b", sourceID: sourceID),
            testSong(id: "c", path: "i.c", sourceID: sourceID),
        ]
        let firstPlaylistID = AppleMusicLibraryIdentity.userPlaylistIDPrefix + "p.first"
        let secondPlaylistID = AppleMusicLibraryIdentity.userPlaylistIDPrefix + "p.second"
        let emptyPlaylistID = AppleMusicLibraryIdentity.userPlaylistIDPrefix + "p.empty"
        let collections = [
            LibraryFolderVirtualCollectionDescriptor(
                sourceID: sourceID,
                identity: AppleMusicLibraryIdentity.systemPlaylistID,
                displayName: "Library Songs",
                kind: .librarySongs,
                songIDs: ["a", "b", "c", "a"]
            ),
            LibraryFolderVirtualCollectionDescriptor(
                sourceID: sourceID,
                identity: firstPlaylistID,
                displayName: "Shared Name",
                kind: .playlist,
                songIDs: ["a", "b", "a"]
            ),
            LibraryFolderVirtualCollectionDescriptor(
                sourceID: sourceID,
                identity: secondPlaylistID,
                displayName: "Shared Name",
                kind: .playlist,
                songIDs: ["a", "c"]
            ),
            LibraryFolderVirtualCollectionDescriptor(
                sourceID: sourceID,
                identity: emptyPlaylistID,
                displayName: "Empty",
                kind: .playlist,
                songIDs: []
            ),
            LibraryFolderVirtualCollectionDescriptor(
                sourceID: sourceID,
                identity: AppleMusicLibraryIdentity.notInPlaylistCollectionID,
                displayName: "Not in a Playlist",
                kind: .notInPlaylist,
                songIDs: ["b"]
            ),
        ]
        let index = LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: songs,
            virtualCollections: collections
        )
        let sourceNode = try #require(index.sourceNode(for: sourceID))
        let children = index.children(of: sourceNode.id)
        let libraryNode = try #require(children.first { $0.kind == .librarySongs })
        let firstPlaylist = try #require(children.first {
            $0.id.normalizedRelativePath == firstPlaylistID
        })
        let secondPlaylist = try #require(children.first {
            $0.id.normalizedRelativePath == secondPlaylistID
        })
        let emptyPlaylist = try #require(children.first {
            $0.id.normalizedRelativePath == emptyPlaylistID
        })
        let unassigned = try #require(children.first { $0.kind == .notInPlaylist })

        #expect(children.contains { $0.kind == .uncategorized } == false)
        #expect(sourceNode.descendantSongCount == 3)
        #expect(libraryNode.directSongCount == 3)
        #expect(index.directSongIDs(in: firstPlaylist.id) == ["a", "b"])
        #expect(index.directSongIDs(in: secondPlaylist.id) == ["a", "c"])
        #expect(emptyPlaylist.directSongCount == 0)
        #expect(index.directSongIDs(in: unassigned.id) == ["b"])
        #expect(firstPlaylist.id != secondPlaylist.id)
        #expect(firstPlaylist.displayName == secondPlaylist.displayName)
        #expect(index.nodeID(containingSongID: "a") == libraryNode.id)
        #expect(LibraryFolderBrowsePolicy.visibleSongIDs(
            in: firstPlaylist.id,
            index: index,
            orderedBy: ["c", "b", "a"]
        ) == ["b", "a"])
        #expect(LibraryFolderBrowsePolicy.actionSongIDs(
            in: sourceNode.id,
            index: index,
            orderedBy: ["c", "b", "a"]
        ) == ["c", "b", "a"])

        let renamed = LibraryFolderIndexBuilder.build(
            sources: [source],
            songs: songs,
            virtualCollections: collections.map { collection in
                guard collection.identity == firstPlaylistID else { return collection }
                return LibraryFolderVirtualCollectionDescriptor(
                    sourceID: collection.sourceID,
                    identity: collection.identity,
                    displayName: "Renamed",
                    kind: collection.kind,
                    songIDs: collection.songIDs
                )
            }
        )
        #expect(renamed.node(withID: firstPlaylist.id)?.displayName == "Renamed")
    }

    @Test("Source-local replacement handles scan additions, deletion, rename, and disable")
    func appliesSourceIncrementally() throws {
        let sourceA = LibraryFolderSourceDescriptor(
            sourceID: "a",
            displayName: "A",
            scanRoots: ["/A"],
            pathSemantics: .hierarchical
        )
        let sourceB = LibraryFolderSourceDescriptor(
            sourceID: "b",
            displayName: "B",
            scanRoots: ["/B"],
            pathSemantics: .hierarchical
        )
        let original = LibraryFolderIndexBuilder.build(
            sources: [sourceA, sourceB],
            songs: [
                testSong(id: "a-1", path: "/A/one.flac", sourceID: "a"),
                testSong(id: "b-1", path: "/B/one.flac", sourceID: "b"),
            ]
        )
        let originalAID = try #require(original.sourceNode(for: "a")?.id)
        let originalB = try #require(original.sourceNode(for: "b"))

        let renamedA = LibraryFolderSourceDescriptor(
            sourceID: "a",
            displayName: "Renamed A",
            scanRoots: ["/A"],
            pathSemantics: .hierarchical
        )
        let added = original.replacingSource(renamedA, songs: [
            testSong(id: "a-1", path: "/A/one.flac", sourceID: "a"),
            testSong(id: "a-2", path: "/A/two.flac", sourceID: "a"),
        ])

        #expect(added.songCount == 3)
        #expect(added.sourceNode(for: "a")?.id == originalAID)
        #expect(added.sourceNode(for: "a")?.displayName == "Renamed A")
        #expect(added.sourceNode(for: "b") == originalB)
        #expect(added.nodeID(containingSongID: "a-2") != nil)

        let deleted = added.replacingSource(renamedA, songs: [
            testSong(id: "a-2", path: "/A/two.flac", sourceID: "a"),
        ])
        #expect(deleted.songCount == 2)
        #expect(deleted.nodeID(containingSongID: "a-1") == nil)

        let disabledA = LibraryFolderSourceDescriptor(
            sourceID: "a",
            displayName: "Renamed A",
            scanRoots: ["/A"],
            pathSemantics: .hierarchical,
            isEnabled: false
        )
        let disabled = deleted.replacingSource(disabledA, songs: [])
        #expect(disabled.sourceNode(for: "a") == nil)
        #expect(disabled.songCount == 1)

        let reenabled = disabled.replacingSource(renamedA, songs: [
            testSong(id: "a-2", path: "/A/two.flac", sourceID: "a"),
        ])
        #expect(reenabled.sourceNode(for: "a")?.id == originalAID)
        #expect(reenabled.removingSource("b").sourceNode(for: "b") == nil)
    }

    @Test("Detached store caches immutable indexes by collection version")
    func cachesBackgroundBuilds() async {
        let store = LibraryFolderIndexStore()
        let source = LibraryFolderSourceDescriptor(
            sourceID: "source",
            displayName: "Source",
            scanRoots: ["/"],
            pathSemantics: .hierarchical
        )
        let songs = [testSong(id: "one", path: "/one.flac", sourceID: "source")]
        let firstVersion = LibraryFolderIndexVersion(
            collectionRevision: 1,
            replacementToken: UUID()
        )
        let secondVersion = LibraryFolderIndexVersion(
            collectionRevision: 2,
            replacementToken: UUID()
        )
        let renamedSourceVersion = LibraryFolderIndexVersion(
            collectionRevision: 2,
            replacementToken: secondVersion.replacementToken,
            sourceRevision: 1
        )
        let virtualCollectionVersion = LibraryFolderIndexVersion(
            collectionRevision: 2,
            replacementToken: secondVersion.replacementToken,
            sourceRevision: 1,
            virtualCollectionRevision: 1
        )

        let first = await store.index(version: firstVersion, sources: [source], songs: songs)
        let firstAgain = await store.index(version: firstVersion, sources: [source], songs: songs)
        let second = await store.index(version: secondVersion, sources: [source], songs: songs)
        let renamed = await store.index(
            version: renamedSourceVersion,
            sources: [LibraryFolderSourceDescriptor(
                sourceID: "source",
                displayName: "Renamed Source",
                scanRoots: ["/"],
                pathSemantics: .hierarchical
            )],
            songs: songs
        )
        let virtual = await store.index(
            version: virtualCollectionVersion,
            sources: [source],
            songs: songs,
            virtualCollections: [LibraryFolderVirtualCollectionDescriptor(
                sourceID: "source",
                identity: "library",
                displayName: "Library Songs",
                kind: .librarySongs,
                songIDs: ["one"]
            )]
        )

        #expect(first === firstAgain)
        #expect(first !== second)
        #expect(second !== renamed)
        #expect(renamed !== virtual)
        #expect(renamed.sourceNode(for: "source")?.displayName == "Renamed Source")
        #expect(virtual.sourceNode(for: "source").flatMap {
            virtual.children(of: $0.id).first
        }?.kind == .librarySongs)
    }

    @Test("Builds a compact 100k-song prefix index within the regression budget")
    func buildsHundredThousandSongs() throws {
        let roots = (0..<8).map { "/root-\($0)" }
        let source = LibraryFolderSourceDescriptor(
            sourceID: "large",
            displayName: "Large Library",
            scanRoots: roots,
            pathSemantics: .hierarchical
        )
        var songs: [Song] = []
        songs.reserveCapacity(100_000)
        for index in 0..<100_000 {
            songs.append(testSong(
                id: "song-\(index)",
                path: "/root-\(index % 8)/Artist-\(index % 1_000)/Album-\(index % 5_000)/song-\(index).flac",
                sourceID: "large"
            ))
        }

        let clock = ContinuousClock()
        let start = clock.now
        let folderIndex = LibraryFolderIndexBuilder.build(sources: [source], songs: songs)
        let elapsed = start.duration(to: clock.now)
        let sourceNode = try #require(folderIndex.sourceNode(for: "large"))

        #expect(folderIndex.songCount == 100_000)
        #expect(sourceNode.descendantSongCount == 100_000)
        #expect(folderIndex.nodeCount < 7_000)
        #expect(elapsed < .seconds(15))
    }

    @Test("First matching songs follow the descendant order and stop once enough are found")
    func firstSongIDsStopsEarly() throws {
        let source = LibraryFolderSourceDescriptor(sourceID: "local", displayName: "Music", scanRoots: ["/"], pathSemantics: .hierarchical, pathEncoding: .native)
        let index = LibraryFolderIndexBuilder.build(sources: [source], songs: [
            testSong(id: "root", path: "/root.flac", sourceID: "local"),
            testSong(id: "a1", path: "/A/1.flac", sourceID: "local"),
            testSong(id: "a2", path: "/A/2.flac", sourceID: "local"),
            testSong(id: "b1", path: "/B/1.flac", sourceID: "local"),
            testSong(id: "c1", path: "/B/C/1.flac", sourceID: "local"),
        ])
        let sourceNode = try #require(index.sourceNode(for: "local"))
        let all = index.songIDs(in: sourceNode.id, scope: .descendants)
        let skipped: Set<String> = ["a1"]
        var asked = 0
        let first = index.firstSongIDs(in: sourceNode.id, limit: 2, where: { songID in
            asked += 1
            return !skipped.contains(songID)
        })
        #expect(first == Array(all.filter { !skipped.contains($0) }.prefix(2)))
        #expect(asked == (all.firstIndex(of: first[1]) ?? -1) + 1)
        #expect(index.firstSongIDs(in: sourceNode.id, limit: 10, where: { _ in true }) == all)
        #expect(index.firstSongIDs(in: sourceNode.id, limit: 0, where: { _ in true }).isEmpty)
        #expect(index.firstSongIDs(in: sourceNode.id, limit: 3, where: { _ in true }, isCancelled: { true }).count <= 3)
    }

    @Test("Provider hierarchy attaches directory items only while resolving files directly from SourceSyncIndex")
    func attachesProviderHierarchyDeterministically() throws {
        func item(_ path: String, name: String?, parent: String?, directory: Bool) -> (String, SourceSyncIndexedItem) {
            (path, SourceSyncIndexedItem(
                stableKey: path, path: path, displayName: name, parentPath: parent,
                isDirectory: directory, size: 0, modifiedDate: nil, revision: nil
            ))
        }
        let syncIndex = SourceSyncIndex(Dictionary(uniqueKeysWithValues: [
            item("id-b", name: "Beta  ", parent: nil, directory: true),
            item("id-a", name: "Alpha", parent: nil, directory: true),
            item("f1", name: "song.flac", parent: "id-a", directory: false),
        ]))
        let descriptor = LibraryFolderSourceDescriptor(sourceID: "drive", displayName: "Drive", scanRoots: [], pathSemantics: .opaque)
        let attached = descriptor.attachingProviderHierarchy(syncIndex: syncIndex, rootDisplayNames: [:], usesIndexedRoots: true)
        let hierarchy = try #require(attached.providerHierarchy)
        #expect(hierarchy.roots.map(\.path) == ["id-a", "id-b"])
        #expect(hierarchy.roots.map(\.displayName) == ["Alpha", "Beta"])
        #expect(hierarchy.items.map(\.path) == ["id-a", "id-b"])
        #expect(attached.placementNodeID(for: testSong(id: "s1", path: "f1", sourceID: "drive")) == LibraryFolderNodeID(sourceID: "drive", kind: .scanRoot, normalizedRelativePath: "id-a"))
        #expect(descriptor.attachingProviderHierarchy(syncIndex: SourceSyncIndex(), rootDisplayNames: [:], usesIndexedRoots: true) == descriptor)
    }
}

@Suite("Song library browse-mode preference")
struct LibrarySongBrowseModePreferenceTests {
    @Test("First upgrade persists folder mode as the default")
    func defaultsToFolderOnUpgrade() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(defaults.object(forKey: LibrarySongBrowseModePreference.storageKey) == nil)
        #expect(LibrarySongBrowseModePreference.load(from: defaults) == .folder)
        #expect(defaults.string(forKey: LibrarySongBrowseModePreference.storageKey) == "folder")
    }

    @Test("A caller can use flat mode as its platform default")
    func defaultsToFlatWhenRequested() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(
            LibrarySongBrowseModePreference.load(
                from: defaults,
                defaultMode: .flat
            ) == .flat
        )
        #expect(defaults.string(forKey: LibrarySongBrowseModePreference.storageKey) == "flat")
    }

    @Test("An explicit folder choice overrides a later flat platform default")
    func preservesFolderChoiceAgainstFlatDefault() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        LibrarySongBrowseModePreference.save(.folder, to: defaults)

        #expect(
            LibrarySongBrowseModePreference.load(
                from: defaults,
                defaultMode: .flat
            ) == .folder
        )
    }

    @Test("An explicit flat choice survives a new defaults instance")
    func persistsFlatChoice() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        LibrarySongBrowseModePreference.save(.flat, to: defaults)
        let reopened = try #require(UserDefaults(suiteName: suiteName))

        #expect(LibrarySongBrowseModePreference.load(from: reopened) == .flat)
    }

    @Test("Unknown persisted values migrate safely to folder mode")
    func repairsUnknownValue() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("legacy-flat-only", forKey: LibrarySongBrowseModePreference.storageKey)

        #expect(LibrarySongBrowseModePreference.load(from: defaults) == .folder)
        #expect(defaults.string(forKey: LibrarySongBrowseModePreference.storageKey) == "folder")
    }

    @Test("The flat-view switch maps to browse mode and persists both states")
    func mapsFlatViewSwitchToBrowseMode() throws {
        let suiteName = "LibrarySongBrowseModePreferenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(LibrarySongBrowseModePreference.isFlatViewEnabled(in: defaults) == false)

        LibrarySongBrowseModePreference.setFlatViewEnabled(true, to: defaults)
        #expect(LibrarySongBrowseModePreference.load(from: defaults) == .flat)
        #expect(LibrarySongBrowseModePreference.isFlatViewEnabled(in: defaults))

        LibrarySongBrowseModePreference.setFlatViewEnabled(false, to: defaults)
        #expect(LibrarySongBrowseModePreference.load(from: defaults) == .folder)
        #expect(LibrarySongBrowseModePreference.isFlatViewEnabled(in: defaults) == false)
    }
}

private func testSong(
    id: String,
    title: String? = nil,
    path: String,
    sourceID: String
) -> Song {
    Song(
        id: id,
        title: title ?? id,
        duration: 180,
        fileFormat: .flac,
        filePath: path,
        sourceID: sourceID,
        dateAdded: Date(timeIntervalSince1970: 0)
    )
}

@Suite("Folder rescan anchor")
struct LibraryFolderRescanAnchorTests {
    private let source = LibraryFolderSourceDescriptor(
        sourceID: "dav", displayName: "Music", scanRoots: ["/Music"],
        pathSemantics: .hierarchical, pathEncoding: .native
    )

    private func index() -> LibraryFolderIndex {
        LibraryFolderIndexBuilder.build(sources: [source], songs: [
            testSong(id: "root-song", path: "/Music/loose.flac", sourceID: "dav"),
            testSong(id: "deep", path: "/Music/Artist/Album/CD1/01.flac", sourceID: "dav"),
            testSong(id: "album", path: "/Music/Artist/Album/booklet-track.flac", sourceID: "dav"),
        ])
    }

    @Test("A folder with its own songs anchors on one of them")
    func directSongAnchorsAtZeroLevels() throws {
        let index = index()
        let album = try #require(index.nodeID(containingSongID: "album"))
        #expect(album.kind == .folder)
        #expect(LibraryFolderRescanAnchor.make(for: album, in: index)
            == LibraryFolderRescanAnchor(songID: "album", levelsAbove: 0))
    }

    @Test("A folder holding only subfolders counts the levels down to a song")
    func nestedSongAnchorsWithLevels() throws {
        let index = index()
        let album = try #require(index.nodeID(containingSongID: "album"))
        let artist = try #require(index.node(withID: album)?.parentID)
        #expect(index.directSongIDs(in: artist).isEmpty)
        let anchor = try #require(LibraryFolderRescanAnchor.make(for: artist, in: index))
        #expect(anchor.songID == "album" && anchor.levelsAbove == 1
            || anchor.songID == "deep" && anchor.levelsAbove == 2)
        let root = try #require(index.node(withID: artist)?.parentID)
        #expect(root.kind == .scanRoot)
        #expect(LibraryFolderRescanAnchor.make(for: root, in: index)
            == LibraryFolderRescanAnchor(songID: "root-song", levelsAbove: 0))
    }

    @Test("Virtual nodes have nothing to rescan")
    func virtualNodesHaveNoAnchor() throws {
        let index = index()
        let sourceNode = try #require(index.sourceNode(for: "dav"))
        #expect(LibraryFolderRescanAnchor.make(for: sourceNode.id, in: index) == nil)
        let uncategorized = LibraryFolderNodeID(sourceID: "dav", kind: .uncategorized, normalizedRelativePath: "")
        #expect(LibraryFolderRescanAnchor.make(for: uncategorized, in: index) == nil)
    }
}

@Suite("Source sync subtree")
struct SourceSyncSubtreePolicyTests {
    private func item(
        _ path: String, parent: String?, directory: Bool, songs: [String] = []
    ) -> (String, SourceSyncIndexedItem) {
        ("path:\(path.lowercased())", SourceSyncIndexedItem(
            stableKey: "path:\(path.lowercased())", path: path, parentPath: parent,
            isDirectory: directory, songIDs: songs, size: 0, modifiedDate: nil, revision: nil
        ))
    }

    private var index: [String: SourceSyncIndexedItem] {
        Dictionary(uniqueKeysWithValues: [
            item("/Music/Artist", parent: "/Music", directory: true),
            item("/Music/Artist/Album", parent: "/Music/Artist", directory: true),
            item("/Music/Artist/Album/CD1", parent: "/Music/Artist/Album", directory: true),
            item("/Music/Artist/Album/CD1/01.flac", parent: "/Music/Artist/Album/CD1", directory: false, songs: ["deep"]),
            item("/Music/Artist/Album/image.wav", parent: "/Music/Artist/Album", directory: false, songs: ["cue-1", "cue-2"]),
            item("/Music/Other", parent: "/Music", directory: true),
            item("/Music/Other/x.flac", parent: "/Music/Other", directory: false, songs: ["other"]),
        ])
    }

    @Test("Walks up from a song to the requested folder, up to the scan root")
    func resolvesRawDirectory() {
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "deep", levelsAbove: 0, in: index) == "/Music/Artist/Album/CD1")
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "deep", levelsAbove: 2, in: index) == "/Music/Artist")
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "deep", levelsAbove: 3, in: index) == "/Music")
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "deep", levelsAbove: 4, in: index) == nil)
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "cue-2", levelsAbove: 0, in: index) == "/Music/Artist/Album")
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "missing", levelsAbove: 0, in: index) == nil)
    }

    @Test("Lists every known folder below the root and nothing beside it")
    func listsKnownSubtree() {
        #expect(SourceSyncSubtreePolicy.knownDirectories(under: "/Music/Artist", in: index)
            == ["/Music/Artist", "/Music/Artist/Album", "/Music/Artist/Album/CD1"])
        #expect(SourceSyncSubtreePolicy.knownDirectories(under: "/Music/Other", in: index) == ["/Music/Other"])
    }

    @Test("Folder scans use the named directory even before discovery and intersect selected roots")
    func resolvesPickerDirectory() {
        func roots(_ requested: String, _ selected: [String]) -> Set<String> {
            SourceSyncSubtreePolicy.directoryRoots(
                candidates: [requested, "/Music", "/"], selectedRoots: selected, sourceType: .webdav
            )
        }
        #expect(roots("/Music/New/", ["/Music"]) == ["/Music/New"])
        #expect(roots("/Music", ["/Music/A", "/Music/B", "/Other"]) == ["/Music/A", "/Music/B"])
        #expect(roots("/Elsewhere", ["/Music/A"]).isEmpty)
        #expect(roots("/Elsewhere", ["/Music"]).isEmpty)
        #expect(roots("/Music/../Elsewhere", ["/Music"]).isEmpty)
        #expect(SourceSyncSubtreePolicy.directoryRoots(
            candidates: ["music/new/"], selectedRoots: [""], sourceType: .s3
        ) == ["music/new"])
    }

    @Test("ID-addressed scans use the browsing chain only to prove coverage")
    func resolvesUnindexedOpaqueFolder() {
        let selected = ["album-A"]
        #expect(SourceSyncSubtreePolicy.directoryRoots(
            candidates: ["new-folder-ID", "album-A", "/"], selectedRoots: selected, sourceType: .pan115
        ) == ["new-folder-ID"])
        #expect(SourceSyncSubtreePolicy.directoryRoots(
            candidates: ["new-folder-ID", "/"], selectedRoots: selected, sourceType: .pan115
        ).isEmpty)
    }

    @Test("Opaque ids follow the same parent links")
    func opaqueIdentifiers() {
        let opaque = Dictionary(uniqueKeysWithValues: [
            item("folder-a", parent: "root-id", directory: true),
            item("folder-b", parent: "folder-a", directory: true),
            item("file-1", parent: "folder-b", directory: false, songs: ["song"]),
        ])
        #expect(SourceSyncSubtreePolicy.directory(containingSongID: "song", levelsAbove: 1, in: opaque) == "folder-a")
        #expect(SourceSyncSubtreePolicy.knownDirectories(under: "folder-a", in: opaque) == ["folder-a", "folder-b"])
    }
}
