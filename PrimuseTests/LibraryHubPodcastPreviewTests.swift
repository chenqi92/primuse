import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 资料库首页「播客」一行的小封面在主线程外读好留在模型里,视图求值只拿这一份。
@MainActor
final class LibraryHubPodcastPreviewTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        cleanups.forEach { $0() }
        cleanups.removeAll()
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hub-podcast-preview-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func episode(_ id: String, show: String, sourceID: String) -> Song {
        Song(id: id, title: id, albumID: show, albumTitle: show, duration: 240, fileFormat: .flac,
             filePath: "/audiobookshelf/items/\(show)/episodes/\(id).flac", sourceID: sourceID, genre: "Podcast")
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPreviewIsReadOnceForRepeatedEvaluationsAndFollowsCatalogAndSourceChanges() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let sourceID = UUID().uuidString
        let alpha = [episode("alpha-1", show: "Alpha", sourceID: sourceID), episode("alpha-2", show: "Alpha", sourceID: sourceID)]
        library.addSongs(alpha)
        await library.waitForPendingIndex()
        let direct = await library.localPodcastPreviewSongsOffTheMain()
        XCTAssertEqual(direct?.map(\.id), ["alpha-1"])
        XCTAssertEqual(library.localPodcastShowCount, 1)

        let preview = LibraryHubPodcastPreview.shared(for: library)
        XCTAssertTrue(preview === LibraryHubPodcastPreview.shared(for: library))
        XCTAssertEqual(preview.currentEpisodes, [])
        await waitUntil { preview.episodes.map(\.id) == ["alpha-1"] }
        XCTAssertEqual(preview.episodes.map(\.id), ["alpha-1"])
        // 一次首页重画里这一行会被求值好几遍:输入没变就不再读目录。
        for _ in 0..<50 { _ = preview.currentEpisodes }
        XCTAssertEqual(preview.startedReads, 1)

        // 同一个源再入库一次要带上原来的歌(默认按源整份替换)。
        library.addSongs(alpha + [episode("beta-1", show: "Beta", sourceID: sourceID)])
        await library.waitForPendingIndex()
        let shownWhileReading = preview.currentEpisodes
        XCTAssertEqual(shownWhileReading.map(\.id), ["alpha-1"])
        // 视图跟着目录修订号重画时会再问一次(书的分组可能晚一步到):这里照样每轮问一次。
        await waitUntil { preview.currentEpisodes.count == 2 }
        XCTAssertEqual(preview.episodes.map(\.id), ["alpha-1", "beta-1"])
        XCTAssertGreaterThanOrEqual(preview.startedReads, 2)

        library.updateDisabledSourceIDs([sourceID])
        await library.waitForPendingIndex()
        await waitUntil { preview.currentEpisodes.isEmpty }
        XCTAssertEqual(preview.episodes, [])
    }

    func testPlaylistListIsFilteredOnceUntilPlaylistsOrHiddenMirrorsChange() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        library.addSongs([Song(id: "remote", title: "Remote", fileFormat: .mp3, filePath: "/songs/remote.mp3", sourceID: "server-a")])
        await library.waitForPendingIndex()
        let first = library.createPlaylist(name: "First")
        let mirrorID = ServerPlaylistIdentity.playlistID(sourceID: "server-a", serverPlaylistID: "favorites")
        library.ensurePlaylist(id: mirrorID, name: "favorites")
        library.replaceMirrorPlaylistSongs(playlistID: mirrorID, songIDs: ["remote"], coverArtPath: nil)
        let listed = library.playlists
        let before = library.playlistListingMemo.computeCount
        for _ in 0..<50 { XCTAssertEqual(library.playlists, listed) }
        XCTAssertEqual(library.playlistListingMemo.computeCount, before)
        XCTAssertTrue(Set(listed.map(\.id)).isSuperset(of: [first.id, mirrorID]))

        XCTAssertTrue(library.renamePlaylist(id: first.id, to: "Renamed"))
        let renamed = library.playlists
        XCTAssertEqual(renamed.first { $0.id == first.id }?.name, "Renamed")
        let afterRename = library.playlistListingMemo.computeCount
        XCTAssertGreaterThan(afterRename, before)
        for _ in 0..<10 { XCTAssertEqual(library.playlists, renamed) }
        XCTAssertEqual(library.playlistListingMemo.computeCount, afterRename)

        library.hideMirrorPlaylist(id: mirrorID)
        let afterHide = Set(library.playlists.map(\.id))
        XCTAssertTrue(afterHide.contains(first.id))
        XCTAssertFalse(afterHide.contains(mirrorID))
        XCTAssertGreaterThan(library.playlistListingMemo.computeCount, afterRename)
        let hidden = try XCTUnwrap(library.hiddenMirrorPlaylists(forSourceID: "server-a").first)
        library.restoreHiddenMirrorPlaylist(hidden)
        XCTAssertTrue(Set(library.playlists.map(\.id)).contains(mirrorID))
    }
}
