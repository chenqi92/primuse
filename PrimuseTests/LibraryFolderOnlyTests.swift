import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 音乐源里的文件夹标成「其他」(#651):里面的歌不进歌曲、专辑、艺人、流派、智能歌单和整库随机,目录里照旧列着、放得了,
/// 自己加进歌单、标了喜欢的也都在。改回来原样回到各个列表。只重判那个文件夹里的歌,曲库不冻,也不整库重建。
@MainActor
final class LibraryFolderOnlyTests: IncomingRowsTwinTestCase {
    private static let tapes = "/Music/Mixtape"
    private var taggedPaths: Set<String> = []

    override func setUp() async throws {
        try await super.setUp()
        SpokenWordStore.shared.updateFolderTagSources([
            MusicSource(id: Self.sourceA, name: "A", type: .smb), MusicSource(id: Self.sourceB, name: "B", type: .smb),
        ], pruningStaleTags: false)
    }

    override func tearDown() async throws {
        // 标签表是测试宿主里共用的那一份:用过的都去掉。
        for path in taggedPaths { SpokenWordStore.shared.setSpokenWordFolder(false, sourceID: Self.sourceA, path: path) }
        SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
        try await super.tearDown()
    }

    private func tag(_ kind: ListeningContentKind?, _ path: String, in library: MusicLibrary, _ step: String) async {
        taggedPaths.insert(path)
        if let kind {
            SpokenWordStore.shared.setFolderKind(kind, sourceID: Self.sourceA, path: path)
        } else {
            SpokenWordStore.shared.setSpokenWordFolder(false, sourceID: Self.sourceA, path: path)
        }
        library.refreshContentClassification()
        await assertShadowMatches(library, step)
    }

    /// 样例库:两个源都开着,`/Music/Mixtape` 里是第 5 到第 7 首。
    private func filledLibrary(_ prefix: String) async -> (library: MusicLibrary, songs: [Song]) {
        let songs = Self.fixture(prefix: prefix)
        let library = makeLibrary()
        library.addSongs(songs, affectedSourceIDs: [Self.sourceA, Self.sourceB])
        await assertShadowMatches(library, "fixture")
        return (library, songs)
    }

    // MARK: - Out of the lists, and back

    func testSongsLeaveTheMusicListsButStayInPlaylistsAndComeBack() async throws {
        let (library, songs) = await filledLibrary("fo1")
        let blue = songs[0...3].map(\.id), tapes = songs[4...6].map(\.id)
        XCTAssertTrue(songs[4...6].allSatisfy { $0.filePath.hasPrefix(Self.tapes + "/") }, "fixture")
        let mixed = library.createPlaylist(name: "Mixed", songIDs: [blue[0]] + tapes)
        let onlyTapes = library.createPlaylist(name: "Only tapes", songIDs: tapes)
        library.likeSongs([blue[1], tapes[0]])
        await assertShadowMatches(library, "playlists")
        let before = modelPicture(library)
        let playlistsBefore = library.playlists.map(\.id)
        let inSourceA = songs.filter { $0.sourceID == Self.sourceA }.count
        let smart = SmartPlaylist(name: "Comps", rules: [.init(field: .title, op: .contains, value: "Comp")])
        func smartMatches() async -> Set<String> {
            Set(await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared))
        }
        let matchedBefore = await smartMatches()
        XCTAssertEqual(matchedBefore, Set(tapes))

        await tag(.folderOnly, Self.tapes, in: library, "folder only")
        XCTAssertEqual(library.folderOnlySongIDs, Set(tapes))
        XCTAssertTrue(library.nonMusicSongIDs.isSuperset(of: tapes))
        XCTAssertTrue(library.ambientSongIDs.isDisjoint(with: tapes))
        XCTAssertTrue(library.spokenWordSongIDs.isDisjoint(with: tapes))
        XCTAssertTrue(Set(library.musicSongs.map(\.id)).isDisjoint(with: tapes))
        XCTAssertFalse(library.visibleAlbums.contains { $0.title == "Mixtape" })
        XCTAssertFalse(library.visibleArtists.contains { $0.name == "Artist 1" })
        XCTAssertFalse(library.visibleGenres.contains { $0.name == "Rock" })
        let matched = await smartMatches()
        XCTAssertEqual(matched, [])
        let shuffled = await LibraryStartupPlaybackCoordinator.wholeLibraryPlaybackIDs(library: library)
        XCTAssertTrue(shuffled.contains(blue[0]))
        XCTAssertTrue(Set(shuffled).isDisjoint(with: tapes))

        // 看得见、数得到、自己放进歌单里的都在。
        XCTAssertEqual(Set(library.visibleSongs.map(\.id)), Set(songs.map(\.id)))
        XCTAssertNotNil(library.visibleSong(id: tapes[0]))
        XCTAssertEqual(library.visibleSongCount(forSourceID: Self.sourceA), inSourceA)
        XCTAssertEqual(library.excludedSongCountsBySourceID(), [:])
        XCTAssertEqual(library.songCount(forPlaylist: mixed.id), 4)
        XCTAssertEqual(library.playlistSongs(onlyTapes.id).map(\.id), tapes)
        XCTAssertEqual(library.playlists.map(\.id), playlistsBefore)
        XCTAssertEqual(library.songCount(forPlaylist: MusicLibrary.likedSongsPlaylistID), 2)

        await tag(nil, Self.tapes, in: library, "back")
        XCTAssertEqual(library.folderOnlySongIDs, [])
        XCTAssertEqual(modelPicture(library), before)
        let matchedAgain = await smartMatches()
        XCTAssertEqual(matchedAgain, Set(tapes))
    }

    /// 之后扫描进来的、删掉的、另外标成音乐的子文件夹:列表与 `folderOnlySongIDs` 都跟着走。
    func testScansRemovalsAndTaggedSubfoldersAreFollowed() async throws {
        let (library, songs) = await filledLibrary("fo2")
        let tapes = songs[4...6].map(\.id)
        await tag(.folderOnly, Self.tapes, in: library, "folder only")
        let added = Self.row("fo2-new", "New Tape", album: "Side B", artist: "Artist 9", path: Self.tapes + "/Side B/4.flac")
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await assertShadowMatches(library, "scan")
        XCTAssertEqual(library.folderOnlySongIDs, Set(tapes + [added.id]))
        XCTAssertNotNil(library.visibleSong(id: added.id))
        XCTAssertFalse(library.musicSongs.contains { $0.id == added.id })

        await tag(.music, Self.tapes + "/Side B", in: library, "own tag")
        XCTAssertEqual(library.folderOnlySongIDs, Set(tapes))
        XCTAssertTrue(library.musicSongs.contains { $0.id == added.id })

        library.deleteSong(songs[4])
        await assertShadowMatches(library, "removal")
        XCTAssertEqual(library.folderOnlySongIDs, Set(tapes.dropFirst()))
    }

    func testATagChangeLooksAtTheFolderOnlyAndNeverFreezesReaders() async throws {
        let (library, _) = await filledLibrary("fo3")
        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        let generation = try XCTUnwrap(mirror.readableCatalog).groupingGeneration()
        let before = mirror.statistics
        for (index, kind) in [ListeningContentKind.folderOnly, .excluded, .folderOnly, .ambient, nil].enumerated() {
            await tag(kind, Self.tapes, in: library, "change \(index)")
            XCTAssertEqual(mirror.statistics.folderTagPasses, before.folderTagPasses + index + 1)
        }
        XCTAssertEqual(mirror.statistics.groupingRebuilds, before.groupingRebuilds)
        XCTAssertEqual(mirror.statistics.frozenReads, before.frozenReads)
        XCTAssertEqual(try XCTUnwrap(mirror.readableCatalog).groupingGeneration(), generation)
    }

    // MARK: - The folder pages

    /// 歌曲页的目录版式:点开那个文件夹有歌,曲目顺序和跟着列表排序都一样,上一级「播放全部」里也有,不重复。
    func testTheFolderStillListsItsSongsInEitherOrder() async throws {
        let (library, songs) = await filledLibrary("fo4")
        let tapes = songs[4...6].map(\.id)
        await tag(.folderOnly, Self.tapes, in: library, "folder only")
        // 扫描目录写明:没有扫描目录的源不分文件夹,歌都直接在源的根下。
        let descriptor = LibraryFolderSourceDescriptor(
            sourceID: Self.sourceA, displayName: "A", scanRoots: ["/Music", "/Books", "/Ambient"],
            pathSemantics: .hierarchical, pathEncoding: .native
        )
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let index = try await reader.folderIndex { catalog, isCancelled in
            try LibraryFolderIndexBuilder.build(
                sources: [descriptor],
                catalog: LibraryFolderCatalogInput(
                    catalog: catalog, kinds: LibraryCatalogContentKind.folderKinds, ordersSpokenWordLikeShelf: false
                ),
                isCancelled: isCancelled
            )
        }
        let folder = try XCTUnwrap(index.nodeID(containingSongID: tapes[0]))
        let root = try XCTUnwrap(index.sourceNode(for: Self.sourceA)?.id)
        let music = library.musicSongs
        let inRoot = Set(music.filter { $0.sourceID == Self.sourceA }.map(\.id)).union(tapes)
        for followsListSort in [false, true] {
            let cache = LibraryFolderBrowserCache()
            cache.publish(index, folderOnlySongIDs: library.folderOnlySongIDs)
            cache.followsListSort = followsListSort
            let list = SongListCache()
            list.publish(SongListSnapshotBuilder.build(songs: music, order: .title), pruneRowModels: false, resolve: { _ in nil })
            XCTAssertEqual(cache.orderedSongIDs(in: folder, scope: .visible, listCache: list), tapes, "sorted: \(followsListSort)")
            let all = cache.orderedSongIDs(in: root, scope: .action, listCache: list)
            XCTAssertEqual(Set(all), inRoot)
            XCTAssertEqual(all.count, inRoot.count, "no song twice")
        }
    }
}
