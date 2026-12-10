import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 右键「添加到歌单」直接展开的那几个歌单:列哪些、按什么顺序、列多少;点了之后加进去不重复,新建时名字要有字。
@MainActor
final class PlaylistQuickAddTargetsTests: XCTestCase {
    private func makeLibrary() async -> (MusicLibrary, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistQuickAdd-\(UUID().uuidString)", isDirectory: true)
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        return (library, directory)
    }

    func testTargetsFollowThePlaylistOrderUpToTheLimitWithoutLikedSongs() async throws {
        let (library, directory) = await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in (0..<30).reversed() {
            _ = library.createPlaylist(name: String(format: "P%02d", index))
        }
        let targets = PlaylistQuickAddTargets.make(
            songs: [], library: library, sourcesStore: nil, sourceManager: nil, order: .name
        )
        XCTAssertEqual(targets.local.count, PlaylistQuickAddTargets.localLimit)
        XCTAssertTrue(targets.hasMoreLocal)
        XCTAssertEqual(targets.local.first?.name, "P00")
        XCTAssertEqual(targets.local.last?.name, "P24")
        XCTAssertFalse(targets.local.contains { $0.id == MusicLibrary.likedSongsPlaylistID })
        // 没有给音乐源时不列服务器歌单。
        XCTAssertTrue(targets.server.isEmpty)
        XCTAssertNil(targets.serverTitle)
    }

    func testQuickAddSkipsDuplicatesAndOnlyCreatesNamedPlaylists() async throws {
        let (library, directory) = await makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        library.addSongs(["a", "b"].map {
            Song(id: $0, title: $0.uppercased(), fileFormat: .flac, filePath: "/\($0).flac", sourceID: "local")
        })
        await library.waitForPendingIndex()

        let mix = library.createPlaylist(name: "Mix")
        PlaylistQuickAdd.add(songIDs: ["a", "b", "a"], to: mix, library: library)
        PlaylistQuickAdd.add(songIDs: ["a"], to: mix, library: library)
        XCTAssertEqual(library.songCount(forPlaylist: mix.id), 2)

        XCTAssertNil(PlaylistQuickAdd.createPlaylist(named: "   ", adding: ["a"], library: library))
        let road = try XCTUnwrap(PlaylistQuickAdd.createPlaylist(named: " Road ", adding: ["b"], library: library))
        XCTAssertEqual(road.name, "Road")
        XCTAssertTrue(library.contains(songID: "b", inPlaylist: road.id))
        XCTAssertFalse(library.contains(songID: "a", inPlaylist: road.id))
    }
}
