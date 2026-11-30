import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U12:设备互传在歌曲模型不在内存里时(真放掉、这次启动没装)照常 —— 发送一侧的整库树每个源从曲库目录建,
/// 源上的歌数、组与先后、每组几首、能发几首、一组展开后的先后、勾一组 / 整个源给出的 id、行上的歌与模型在内存里时相同;
/// 接收一侧收到歌词文件后按文件名主干找到的歌相同(原来放掉之后读的是空数组,一首都不清)。不装模型、不读整库数组。
/// 目录读不了时找歌占用模型、装回来再找(结果相同),不当成「没有这样的歌」。
@MainActor
final class DeviceTransferCatalogTests: LibraryReadyCatalogFixture {
    private func lyricStems() -> Set<String> {
        // 一首普通的歌、CUE 两轨共用的文件、停用源里的一首、对不上的一条。
        ["/Music/Ada/Blue Room/1", "/Music/Live/set", "/Share/Ada/Blue Room/2", "/Music/Nowhere/none"]
    }

    private func sources() -> [MusicSource] {
        [MusicSource(id: Self.sourceA, name: "A", type: .smb), MusicSource(id: Self.sourceB, name: "B", type: .webdav)]
    }

    private struct Expected {
        var lyricsA: [String]
        var lyricsB: [String]
        var counts: [String: Int]
        var selectedSources: Set<String>
        var index: WiFiTransferLibraryIndex
        var ordered: [WiFiTransferLibraryGroupID: [String]]
        var toggles: [WiFiTransferLibraryGroupID: Set<String>]
        var all: Set<String>
        var songs: [String: Song]
    }

    private func expected(_ library: MusicLibrary, selected: Set<String>) async throws -> Expected {
        XCTAssertTrue(library.isReady)
        let stems = lyricStems()
        let lyricsA = library.songs.filter {
            $0.sourceID == Self.sourceA && stems.contains(URL(fileURLWithPath: $0.filePath).deletingPathExtension().path)
        }.map(\.id)
        let lyricsB = library.songs.filter {
            $0.sourceID == Self.sourceB && stems.contains(URL(fileURLWithPath: $0.filePath).deletingPathExtension().path)
        }.map(\.id)
        XCTAssertEqual(lyricsA.count, 3, "one song and the two CUE tracks")
        XCTAssertEqual(lyricsB.count, 1, "a disabled source counts as in `songs`")
        let helperA = await WiFiTransferReceivedSongs.songIDs(withLyricsStems: stems, sourceID: Self.sourceA, library: library)
        XCTAssertEqual(helperA, lyricsA, "loaded: the old filter")

        let asked = await TransferLibraryLoad.input(library: library, sources: sources(), selected: selected)
        let input = try XCTUnwrap(asked)
        guard case .catalog = input.songs else {
            XCTFail("single-track: input comes from the catalog")
            throw CancellationError()
        }
        XCTAssertTrue(TransferLibraryLoad.readsTheCatalog(input.version))
        let sourceASongs = library.visibleSongs.filter { $0.sourceID == Self.sourceA }
        let index = try await WiFiTransferLibraryIndex.build(
            sourceID: Self.sourceA, sourceType: .smb, songs: sourceASongs, query: ""
        )
        XCTAssertGreaterThan(index.albums.count, 4)
        var ordered: [WiFiTransferLibraryGroupID: [String]] = [:]
        var toggles: [WiFiTransferLibraryGroupID: Set<String>] = [:]
        for album in index.albums {
            ordered[album.id] = try index.orderedSongIDs(in: album.id)
            toggles[album.id] = try index.toggling(album.id, in: [])
        }
        let songs = Dictionary(uniqueKeysWithValues: library.visibleSongs.map { ($0.id, $0) })
        return Expected(
            lyricsA: lyricsA, lyricsB: lyricsB,
            counts: Dictionary(uniqueKeysWithValues: input.sources.map { ($0.id, $0.count) }),
            selectedSources: input.selectedSources, index: index, ordered: ordered, toggles: toggles,
            all: try index.selectingAll(in: []), songs: songs
        )
    }

    private func assertFromTheCatalog(
        _ library: MusicLibrary, _ expected: Expected, selected: Set<String>, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let stems = lyricStems()
        let lyricsA = await WiFiTransferReceivedSongs.songIDs(withLyricsStems: stems, sourceID: Self.sourceA, library: library)
        let lyricsB = await WiFiTransferReceivedSongs.songIDs(withLyricsStems: stems, sourceID: Self.sourceB, library: library)
        XCTAssertEqual(lyricsA, expected.lyricsA, "\(step): lyrics stems in A", file: file, line: line)
        XCTAssertEqual(lyricsB, expected.lyricsB, "\(step): lyrics stems in the disabled B", file: file, line: line)

        let input = await TransferLibraryLoad.input(library: library, sources: sources(), selected: selected)
        let loaded = try XCTUnwrap(input, "\(step): the catalog answers", file: file, line: line)
        guard case .catalog(let reader) = loaded.songs else {
            XCTFail("\(step): from the catalog", file: file, line: line)
            return
        }
        XCTAssertTrue(TransferLibraryLoad.readsTheCatalog(loaded.version), file: file, line: line)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: loaded.sources.map { ($0.id, $0.count) }), expected.counts,
                       "\(step): source counts", file: file, line: line)
        XCTAssertEqual(loaded.selectedSources, expected.selectedSources, "\(step): selected sources", file: file, line: line)

        let index = try await TransferLibraryLoad.catalogIndex(
            reader: reader, sourceID: Self.sourceA, sourceType: .smb, query: "", selected: selected
        )
        XCTAssertEqual(index.albums.map(\.id), expected.index.albums.map(\.id), "\(step): groups", file: file, line: line)
        XCTAssertEqual(index.albums.map(\.count), expected.index.albums.map(\.count), file: file, line: line)
        XCTAssertEqual(index.albums.map(\.eligibleCount), expected.index.albums.map(\.eligibleCount), file: file, line: line)
        XCTAssertEqual(index.songCount, expected.index.songCount, file: file, line: line)
        XCTAssertEqual(index.eligibleCount, expected.index.eligibleCount, file: file, line: line)
        XCTAssertEqual(index.selectionCounts(in: selected), expected.index.selectionCounts(in: selected),
                       "\(step): selection counts", file: file, line: line)
        for album in index.albums {
            XCTAssertEqual(try index.orderedSongIDs(in: album.id), expected.ordered[album.id], "\(step): order", file: file, line: line)
            XCTAssertEqual(try index.toggling(album.id, in: []), expected.toggles[album.id], "\(step): toggle", file: file, line: line)
        }
        XCTAssertEqual(try index.selectingAll(in: []), expected.all, "\(step): select all", file: file, line: line)

        // 树本身:重载、第一个源展开从目录建,组展开后行上的歌一批取来,与模型在内存里时按 id 取的同一首。
        let model = TransferLibraryTreeModel()
        await model.reload(
            sources: loaded.sources, query: "", selected: selected, version: loaded.version,
            sourceScopes: [:], selectedSources: loaded.selectedSources, songs: loaded.songs, commit: { _ in }
        )
        XCTAssertFalse(model.awaitingLibrary, file: file, line: line)
        XCTAssertTrue(model.readsTheCatalog, file: file, line: line)
        let tree = try XCTUnwrap(model.indices[Self.sourceA], "\(step): the first source was built", file: file, line: line)
        XCTAssertEqual(tree.albums.map(\.id), expected.index.albums.map(\.id), file: file, line: line)
        XCTAssertEqual(model.sourceSelectedCounts[Self.sourceA, default: 0],
                       expected.index.selectionCounts(in: selected).values.reduce(0, +), file: file, line: line)
        let group = try XCTUnwrap(tree.albums.first { $0.count > 1 }?.id)
        model.toggleAlbum(group)
        model.loadNextPage(group, offset: 0)
        let pageDeadline = ContinuousClock.now + .seconds(10)
        var songIDs: [String] = []
        while ContinuousClock.now < pageDeadline {
            songIDs = (0..<model.rows.count).compactMap {
                if case .song(let id, _) = model.rows.node(at: $0) { return id }
                return nil
            }
            if !songIDs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(songIDs, expected.ordered[group], "\(step): the expanded group's rows", file: file, line: line)
        let rowDeadline = ContinuousClock.now + .seconds(10)
        while songIDs.contains(where: { model.rowSongs.song(id: $0) == nil }), ContinuousClock.now < rowDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        for id in songIDs {
            XCTAssertEqual(model.rowSong(id: id, library: library), expected.songs[id], "\(step): row \(id)", file: file, line: line)
        }
        model.cancel()
    }

    func testDeviceTransferFromTheCatalogEqualsTheModel() async throws {
        let prefix = "transfer"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let selected: Set<String> = ["\(prefix)-blue-1", "\(prefix)-comp-2", "\(prefix)-blueb-1", "\(prefix)-cue-1", "no-such-song"]
        let expected = try await expected(library, selected: selected)
        XCTAssertEqual(expected.selectedSources, [Self.sourceA], "the disabled B's song is not visible")

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, expected, selected: selected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:树什么都不换(nil,不是空的);找歌占用模型、装回来再找,结果相同。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let unreadable = await TransferLibraryLoad.input(library: library, sources: sources(), selected: selected)
        XCTAssertNil(unreadable, "cannot answer: the tree keeps what it has")
        let unreadableLyrics = await WiFiTransferReceivedSongs.songIDs(
            withLyricsStems: lyricStems(), sourceID: Self.sourceA, library: library
        )
        XCTAssertNil(unreadableLyrics, "cannot answer while catalog unreadable")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable, tree")
        revisions.setReadable(true)
        let recovered = await WiFiTransferReceivedSongs.songIDs(
            withLyricsStems: lyricStems(), sourceID: Self.sourceA, library: library
        )
        XCTAssertEqual(recovered, expected.lyricsA)
    }

    func testDeviceTransferAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("transfer-unloaded")
        let prefix = "transfer-unloaded"
        let selected: Set<String> = ["\(prefix)-blue-2", "\(prefix)-mv-apple", "\(prefix)-pod-1"]
        let expected = try await expected(unloaded.source, selected: selected)
        let stats = TwinBaseline()
        try await assertFromTheCatalog(unloaded.library, expected, selected: selected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }

    /// 树从目录取、目录还没答出来时摆转圈(`awaitingLibrary`),不摆「没有歌」;模型在内存里时版本号同原来。
    func testTheTreeWaitsInsteadOfShowingNoSongs() async throws {
        let prefix = "transfer-wait"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        XCTAssertTrue(
            TransferLibraryLoad.readsTheCatalog(TransferLibraryLoad.version(library, sourceIDs: [Self.sourceA])),
            "single-track: keyed on catalog source revisions"
        )
        let model = TransferLibraryTreeModel()
        XCTAssertTrue(model.awaitingLibrary, "nothing answered yet: a spinner, not 'no songs'")
        XCTAssertFalse(model.canSelectAll)
    }
}
