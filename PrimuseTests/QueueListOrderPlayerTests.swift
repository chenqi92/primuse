import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 「播放列表保持」接到播放器上:`queueList` 跟着开关换排法,两种排法看的是同一份队列、同一轮随机先后;
/// 保持时列表循环不在末尾再接一轮。
@MainActor
final class QueueListOrderPlayerTests: XCTestCase {
    func testQueueListFollowsTheKeepOrderSwitch() async throws {
        let suite = "queue-list-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let songs = (0..<6).map { index in
            Song(
                id: "keep-\(index)", title: "Keep \(index)", albumTitle: "Album",
                artistName: "Artist \(index)", trackNumber: index + 1, duration: 200,
                fileFormat: .flac, filePath: "/keep/\(index).flac", sourceID: "local-keep",
                genre: "Pop", year: 2001
            )
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("lib", isDirectory: true))
        library.addSongs(songs, affectedSourceIDs: ["local-keep"])
        await library.waitForPendingIndex()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Queue list tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .all
        player.setQueue(songs, startAt: 2)
        func ids(_ entries: [QueuePresentationEntry]) -> [String] { entries.map(\.entry.song.id) }

        // 不随机:两种排法都是队列本来的先后,序号 1…6。
        XCTAssertFalse(settings.queueKeepsOrder)
        var list = player.queueList(historyLimit: QueueHistoryLayout.pageSize)
        XCTAssertEqual(list.order, .playbackSections)
        XCTAssertEqual(ids(list.rowsBeforeCurrent), ["keep-0", "keep-1"])
        XCTAssertEqual(ids(list.upcoming), ["keep-3", "keep-4", "keep-5"])
        settings.queueKeepsOrder = true
        list = player.queueList(historyLimit: QueueHistoryLayout.pageSize)
        XCTAssertEqual(list.order, .kept)
        XCTAssertEqual(ids(list.rowsBeforeCurrent), ["keep-0", "keep-1"])
        XCTAssertEqual(ids(list.upcoming), ["keep-3", "keep-4", "keep-5"])
        XCTAssertEqual(list.layout.currentOrdinal, 3)
        XCTAssertEqual(list.layout.totalCount, 6)

        // 随机 + 列表循环:保持时就是这一轮洗好的先后,末尾不接下一轮。
        player.shuffleEnabled = true
        player.shuffledIndices = [4, 0, 2, 5, 1, 3]
        player.shufflePosition = 2
        list = player.queueList(historyLimit: QueueHistoryLayout.pageSize)
        XCTAssertEqual(ids(list.rowsBeforeCurrent), ["keep-4", "keep-0"])
        XCTAssertEqual(ids(list.upcoming), ["keep-5", "keep-1", "keep-3"])
        XCTAssertTrue(list.upcoming.allSatisfy { $0.id.roundOffset == 0 })
        XCTAssertEqual(list.layout.totalCount, 6)

        // 分段时同一轮在前,末尾接上下一轮(一首放完会在末尾再出现一次)。
        settings.queueKeepsOrder = false
        list = player.queueList(historyLimit: QueueHistoryLayout.pageSize)
        XCTAssertEqual(ids(list.rowsBeforeCurrent), ["keep-4", "keep-0"])
        XCTAssertEqual(ids(list.upcoming.filter { $0.id.roundOffset == 0 }), ["keep-5", "keep-1", "keep-3"])
        XCTAssertEqual(list.upcoming.filter { $0.id.roundOffset == 1 }.count, songs.count)

        // 排在正在播放前面的只取最近一页。
        list = player.queueList(historyLimit: 1)
        XCTAssertEqual(ids(list.rowsBeforeCurrent), ["keep-0"])
        XCTAssertEqual(list.layout.playedCount, 2)
        XCTAssertEqual(list.layout.hiddenHistoryCount, 1)

        await library.stopCatalogMirror()
    }
}
