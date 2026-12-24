#if os(tvOS)
import XCTest
import PrimuseKit
@testable import PrimuseTV

/// 歌单记住听到哪了：电视这边的接线（成员判断、继续播放跳到的秒数、歌单页主舞台挑哪一张）。
@MainActor
final class TVPlaylistResumeTests: XCTestCase {
    func testTheTabStageOffersToContinueTheLastPlaylistAndResumeLandsOnTheSavedSecond() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let recorder = PlaylistResumeRecorder.shared
        var playlistID = ""
        defer {
            recorder.begin(playlistID: nil)
            PlaylistResumeLedger.shared.remove(playlistID: playlistID)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "resume", name: "Resume", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let titles = ["晨雾码头", "折纸信封", "山谷回声", "灯塔夜航"]
        let songs = titles.enumerated().map { i, title in
            Song(id: "resume-\(i)", title: title, albumTitle: "远湾", artistName: "远湾乐团", duration: 240,
                 fileFormat: .flac, filePath: "/Music/Resume\(i).flac", sourceID: "resume")
        }
        library.addSongs(songs + [Song(id: "elsewhere", title: "别处的歌", albumTitle: "别处", artistName: "别人",
                                       duration: 200, fileFormat: .flac, filePath: "/Music/Elsewhere.flac",
                                       sourceID: "resume")])
        await library.waitForPendingIndex()
        playlistID = library.createPlaylist(name: "通勤路上", songIDs: songs.map(\.id)).id

        // 首页卡片点了直接放整张:照歌单的先后,跳过不喜欢的。
        let card = try XCTUnwrap(store.normalPlaylists.first { $0.id == playlistID })
        library.toggleDisliked(songID: "resume-1")
        let playable = await store.playlistPlaybackIDs(card)
        XCTAssertEqual(playable, ["resume-0", "resume-2", "resume-3"])
        library.toggleDisliked(songID: "resume-1")

        recorder.begin(playlistID: playlistID)
        XCTAssertEqual(store.playlistResumeSelect("resume-2", requested: 0), 0)
        recorder.progress(songID: "resume-2", position: 95, duration: 240, force: true)
        XCTAssertEqual(store.playlistResumeSelect("elsewhere", requested: 0), 0)
        XCTAssertEqual(PlaylistResumeLedger.shared.point(for: playlistID)?.songID, "resume-2",
                       "排进来的别处的歌不算这张歌单的进度")

        let index = TVPlaylistIndex(ordered: store.normalPlaylists, rated: [], ratingsEnabled: false)
        let feature = await store.playlistFeature(candidates: index.stageCandidates, liked: index.liked)
        XCTAssertEqual(feature.playlist.id, playlistID)
        XCTAssertEqual(feature.offer?.index, 2)
        XCTAssertEqual(feature.offer?.position, 95)
        XCTAssertEqual(feature.resumeTitle, "山谷回声")
        XCTAssertEqual(feature.wall.covers.first?.songID, "resume-2", "封面墙上亮着的那一格是上次听到那首的专辑")

        recorder.arm(playlistID: playlistID, songID: "resume-2", position: 95)
        recorder.begin(playlistID: playlistID)
        XCTAssertEqual(store.playlistResumeSelect("resume-2", requested: 0), 95, "继续播放从记下的那一秒开始")
        XCTAssertEqual(store.playlistResumeSelect("resume-3", requested: 0), 0)
    }
}
#endif
