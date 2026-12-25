import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// #645:点「重新读取文件标签」之后、开始读之前:每处入口挑到哪几首、数出几首、排除了几首,读不了的说得出原因,
/// 同一处点两次不会读两遍。
@MainActor
final class TagRereadFlowTests: LibraryReadyCatalogFixture {
    private static let nas = MusicSource(id: "reread-nas", name: "Attic NAS", type: .smb)
    private static let server = MusicSource(id: "reread-server", name: "Harbour Server", type: .navidrome)

    private struct Setup {
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager
        let backfill: MetadataBackfillService
        let flow: TagRereadFlow
    }

    /// NAS 上一张专辑分在两层文件夹里,另有两轨 CUE 和一个流地址;同一张专辑在服务器上也有两首。
    private func makeSetup(_ name: String) async throws -> Setup {
        func song(_ id: String, _ path: String, source: MusicSource, album: String = "Tide", cueStart: TimeInterval? = nil) -> Song {
            Song(
                id: "\(name)-\(id)", title: id, albumTitle: album, artistName: "Lin", albumArtistName: "Lin", duration: 60,
                fileFormat: .flac, filePath: path, sourceID: source.id,
                cueSheetPath: cueStart == nil ? nil : "/Music/Live/Night.cue", cueStartTime: cueStart
            )
        }
        let songs = [
            song("one", "/Music/Tide/1.flac", source: Self.nas),
            song("two", "/Music/Tide/2.flac", source: Self.nas),
            song("bonus", "/Music/Tide/Bonus/3.flac", source: Self.nas),
            song("night-1", "/Music/Live/Night.flac", source: Self.nas, album: "Night", cueStart: 0),
            song("night-2", "/Music/Live/Night.flac", source: Self.nas, album: "Night", cueStart: 90),
            song("radio", "/Music/Live/Harbour Radio.strm", source: Self.nas, album: "Links"),
            song("served-1", "/songs/a1.flac", source: Self.server),
            song("served-2", "/songs/a2.flac", source: Self.server),
        ]
        let library = makeLibrary()
        library.addSongs(songs, affectedSourceIDs: [Self.nas.id, Self.server.id])
        await assertShadowMatches(library, name)
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("\(name)-sources"))
        let sources = [Self.nas, Self.server]
        for source in sources { store.upsert(source) }
        let manager = SourceManager(sourcesProvider: { sources })
        manager.syncOfflineModeSources(sources)
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [Self.nas.id] },
            storageDirectory: directory.appendingPathComponent("\(name)-state")
        ))
        backfill.automaticWorkIsAllowed = { false }
        return Setup(
            library: library, store: store, manager: manager, backfill: backfill,
            flow: TagRereadFlow(library: library, sourcesStore: store, sourceManager: manager, backfill: backfill)
        )
    }

    private func plan(
        _ target: TagRereadFlow.Target, _ setup: Setup, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> TagRereadFlow.Plan {
        guard case .ready(let plan) = await setup.flow.plan(target) else {
            XCTFail("not ready", file: file, line: line)
            throw CancellationError()
        }
        return plan
    }

    private func ids(_ plan: TagRereadFlow.Plan) -> [String] {
        plan.orders.flatMap(\.ids.inMemory).map { String($0.split(separator: "-", maxSplits: 1)[1]) }
    }

    func testEveryPlaceCountsItsSongsBeforeAnythingIsRead() async throws {
        let setup = try await makeSetup("count")
        let source = try await plan(.source(Self.nas), setup)
        XCTAssertEqual(Set(ids(source)), ["one", "two", "bonus"])
        XCTAssertEqual(source.songCount, 3)
        XCTAssertEqual(source.leftOut, 3, "two CUE tracks and a stream link")
        XCTAssertTrue(source.asksFirst, "a whole source says how many songs it is before it starts")
        let text = TagRereadText.confirmation(source)
        XCTAssertTrue(text.contains(Self.nas.name))
        XCTAssertTrue(text.contains(LibraryCountText.songs(3)))

        let index = LibraryFolderIndexBuilder.build(
            sources: [LibraryFolderSourceDescriptor(
                sourceID: Self.nas.id, displayName: "NAS", scanRoots: ["/Music"], pathSemantics: .hierarchical, pathEncoding: .native
            )],
            songs: setup.library.songs
        )
        let folderID = try XCTUnwrap(index.nodeID(containingSongID: "count-one"))
        let folder = try await plan(.folder(try XCTUnwrap(index.node(withID: folderID)), index), setup)
        XCTAssertEqual(Set(ids(folder)), ["one", "two", "bonus"], "the folder with its subfolder")
        XCTAssertEqual(folder.leftOut, 0)
        XCTAssertTrue(folder.asksFirst)
        let root = try await plan(.folder(try XCTUnwrap(index.sourceNode(for: Self.nas.id)), index), setup)
        XCTAssertEqual(root.orders.first?.origin, source.orders.first?.origin, "the source's own node is the whole source")

        let album = try XCTUnwrap(setup.library.visibleAlbums.first { $0.title == "Tide" })
        let both = try await plan(.album(album), setup)
        XCTAssertEqual(Set(ids(both)), ["one", "two", "bonus"])
        XCTAssertEqual(both.orders.map(\.sourceID), [Self.nas.id])
        XCTAssertEqual(both.leftOut, 2, "the server's copies keep the server's tags")
        XCTAssertFalse(both.asksFirst, "an album starts right away, like a single song")

        let selected = ["count-bonus", "count-served-1", "count-gone", "count-night-1"]
        let selection = try await plan(.songs(selected), setup)
        XCTAssertEqual(ids(selection), ["bonus"])
        XCTAssertEqual(selection.leftOut, 3, "a server's song, a CUE track and one that is no longer in the library")
        XCTAssertFalse(selection.asksFirst)
        XCTAssertNil(setup.backfill.userTagReread(forSource: Self.nas.id), "counting reads nothing")
    }

    func testPlacesThatCannotBeReadSayWhy() async throws {
        let setup = try await makeSetup("why")
        guard case .tagsComeFromTheServer(let server) = await setup.flow.plan(.source(Self.server)) else {
            return XCTFail("a server supplies the tags itself")
        }
        XCTAssertEqual(server.id, Self.server.id)
        let night = setup.library.songs.filter { $0.albumTitle == "Night" }
        XCTAssertEqual(night.count, 2)
        guard case .nothingToRead = await setup.flow.plan(.songs(night.map(\.id))) else {
            return XCTFail("CUE tracks have no tags of their own")
        }
        guard case .nothingToRead = await setup.flow.plan(.songs([])) else { return XCTFail("nothing was picked") }

        setup.manager.setSourceManuallyOffline(true, sourceID: Self.nas.id)
        let offline = await setup.flow.plan(.source(Self.nas))
        setup.manager.setSourceManuallyOffline(false, sourceID: Self.nas.id)
        guard case .offline = offline else { return XCTFail("offline mode does not reach the files") }

        var disabled = Self.nas
        disabled.isEnabled = false
        guard case .turnedOff = await setup.flow.plan(.source(disabled)) else {
            return XCTFail("a source turned off on this device is not read")
        }
    }

    func testTheSamePlaceIsNotStartedTwice() async throws {
        let setup = try await makeSetup("twice")
        let first = try await plan(.source(Self.nas), setup)
        XCTAssertTrue(setup.flow.start(first))
        setup.backfill.pauseUserTagReread(sourceID: Self.nas.id)
        guard case .alreadyReading = await setup.flow.plan(.source(Self.nas)) else {
            return XCTFail("the source is already being read")
        }
        XCTAssertFalse(setup.flow.start(first), "a confirmation left open does not start it again")
        XCTAssertEqual(setup.backfill.userTagReread(forSource: Self.nas.id)?.total, 3)
        setup.backfill.cancelUserTagReread(sourceID: Self.nas.id)
        let again = try await plan(.source(Self.nas), setup)
        XCTAssertEqual(again.songCount, 3, "it can be started again after it was cancelled")
    }
}
