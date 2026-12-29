import AppKit
import Foundation
import MediaPlayer
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// Mac 的菜单栏、小窗、迷你播放器、「更多」菜单、控制中心和首页写的章节名与播放页是同一份。
@MainActor
final class MacSpokenWordNamesTests: XCTestCase {
    private func chapter(_ title: String, track: Int, file: String) -> Song {
        Song(
            id: UUID().uuidString, title: title, albumTitle: "【演播甲】纸灯记", artistName: "演播甲",
            albumArtistName: "刘示文", trackNumber: track, duration: 600, fileFormat: .mp3,
            filePath: "/Books/纸灯记/\(file).mp3", sourceID: "books", genre: "Audiobook"
        )
    }

    func testMenuBarControlCenterAndHomeWriteTheChapterTheContentsShow() async throws {
        let songs = [chapter("01-风起", track: 1, file: "a"), chapter("纸灯记", track: 2, file: "02-灯塔")]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-spoken-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory))
        library.addSongs(songs)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let suite = "mac-spoken-names-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let remote = TestMediaRemoteClient()
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(
                defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
            ),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: remote,
            activateAudioSession: { _ in XCTFail("Names must not start audio") }
        )
        defer {
            player.currentSong = nil
            player.stop()
            player.mediaRemote.removeAllTargets()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(player.playbackSessionPersistence.drain().failureDescription)
        }
        player.setQueue(songs, startAt: 1)
        player.currentSong = songs[1]
        player.updateNowPlayingInfo()

        let row = try XCTUnwrap(player.spokenWordContentsRows().first(where: \.isCurrent))
        XCTAssertEqual(row.line, "2. 灯塔")
        // 控制中心。
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "纸灯记")
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, row.line)
        // 菜单栏标题、弹窗三行。
        XCTAssertEqual(MacMenuBarController.statusTitle(
            songTitle: player.nowPlayingItemText.title, lyric: nil, showsTitle: true, islandVisible: false, defaults: defaults
        ).trimmingCharacters(in: .whitespaces), row.line)
        XCTAssertEqual(player.nowPlayingItemText.subtitle, "纸灯记")
        XCTAssertEqual(player.spokenWordDetailLine, "刘示文")
        // 队列面板和迷你播放器的队列:旁边就是同一个序号时不再写一遍,也不写标签里的书名。
        XCTAssertEqual(
            songs.enumerated().map { player.spokenWordQueueTitle(for: $0.element, besideNumber: $0.offset + 1) }, ["风起", "灯塔"]
        )
        // 迷你播放器上面两行。
        XCTAssertEqual(SpokenWordPlayerText.bookTitle(player), "纸灯记")
        XCTAssertEqual(SpokenWordPlayerText.partTitle(player), row.line)
        // 首页「在听的书」。
        let book = try XCTUnwrap(player.currentSpokenWordBook)
        XCTAssertEqual(SpokenWordBookSupport.title(of: book), "纸灯记")
        XCTAssertTrue(MacHomeBookText.detail(book, library: library).hasPrefix("1. 风起"))
        // 放着这本书、服务器的章节名到了:首页的「继续」和控制中心换成同一个。
        player.adoptServerSpokenWordChapters(.init(fileTitles: [songs[0].id: "纸船", songs[1].id: "归舟"]))
        XCTAssertTrue(MacHomeBookText.detail(book, library: library, player: player).hasPrefix("纸船"))
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "归舟")
        player.adoptServerSpokenWordChapters(.init())
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, row.line)

        // 走进文件里的下一章时控制中心只重发一次。
        player.spokenWordChapters = [MediaChapter(startTime: 0, title: "上"), MediaChapter(startTime: 60, title: "下")]
        player.currentTime = 1
        player.refreshCurrentChapter()
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "2. 灯塔 · 上")
        let published = remote.nowPlayingInfoPublishCount
        player.currentTime = 30
        player.refreshCurrentChapter()
        XCTAssertEqual(remote.nowPlayingInfoPublishCount, published)
        player.currentTime = 60
        player.refreshCurrentChapter()
        XCTAssertEqual(remote.nowPlayingInfoPublishCount, published + 1)
        XCTAssertEqual(remote.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "2. 灯塔 · 下")
    }

    func testLyricsWidgetFollowsTheChapterInsideAFile() async {
        let song = Song(id: "book", title: "纸灯记", fileFormat: .mp3, filePath: "/book.mp3", sourceID: "fixture")
        var state = MacWidgetLyricsPublisher.State(
            song: song, artist: "纸灯记", position: 0, isPlaying: true, title: "第一章 来信"
        )
        var titles: [String] = []
        let publisher = MacWidgetLyricsPublisher(
            state: { state }, load: { _ in [LyricLine(id: "line", timestamp: 0, text: "海风吹过灯塔")] },
            enabled: { true }, publish: { if let title = $0?.title { titles.append(title) } },
            notificationCenter: NotificationCenter()
        )
        defer { publisher.stop() }
        publisher.refresh()
        await publisher.waitForPendingPublication()
        publisher.refresh()
        await publisher.waitForPendingPublication()
        XCTAssertEqual(titles, ["第一章 来信"])
        state.title = "第二章 灯塔"
        publisher.refresh()
        await publisher.waitForPendingPublication()
        XCTAssertEqual(titles, ["第一章 来信", "第二章 灯塔"])
    }

    func testContinueLoadsOnlyTheNeededRangeAndAdvancesPastAFinishedPage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SpokenWordStore(storeURL: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let reference = ServerPagedBookReference(provider: .tingReader, sourceID: UUID().uuidString, itemID: "b")
        let progress = PagedSpokenWordProgress.forBook(reference)
        let songs = (1...5).map { chapter("第\($0)章", track: $0, file: "chapter-\($0)") }
        store.markFinished(true, songIDs: songs.prefix(2).map(\.id))
        var requests: [Int] = []
        func fetch(_ offset: Int) -> ServerBookChapterPage {
            requests.append(offset)
            let page = ServerBookChapterPage(
                offset: offset, limit: 2, totalCount: songs.count, songs: Array(songs.dropFirst(offset).prefix(2))
            )
            progress.receive(page, store: store)
            return page
        }
        let next = try await progress.startPage(pageSize: 2, store: store) { fetch($0) }
        XCTAssertEqual(requests, [0, 2])
        XCTAssertEqual(next.startSongID, songs[2].id)
        requests.removeAll()
        let resume = try await progress.startPage(
            requestedID: songs[3].id, requestedIndex: 3, pageSize: 2, store: store
        ) { fetch($0) }
        XCTAssertEqual(requests, [2])
        XCTAssertEqual(resume.startSongID, songs[3].id)
    }

    func testChapterRangeAndResumeControlReflowInNarrowWindows() throws {
        let ranges = ServerBookChapterPage.pageRanges(totalCount: 12_050)
        let bar = SpokenWordBookRangePicker(
            ranges: ranges, active: try XCTUnwrap(ranges.last), listeningIndex: 10_015,
            onSelect: { _ in }, onLocate: { _ in }
        )
        let wide = NSHostingView(rootView: bar.frame(width: 640).fixedSize(horizontal: false, vertical: true))
        let narrow = NSHostingView(rootView: bar.frame(width: 230).fixedSize(horizontal: false, vertical: true))
        XCTAssertGreaterThan(wide.fittingSize.height, 0)
        XCTAssertGreaterThan(narrow.fittingSize.height, wide.fittingSize.height)
    }

    func testMacBookHeaderAlignsCoverTopAndBottomAndSuppressesIdleOfflineProse() {
        var coverFrame: CGRect = .zero
        var titleFrame: CGRect = .zero
        var actionsFrame: CGRect = .zero
        let host = NSHostingView(
            rootView: SpokenWordHeaderRowLayout(spacing: PMSpace.l24, preferredSide: 164, maximumSide: 204) {
                SpokenWordHeaderArtworkSlot { side in
                    Color.black
                        .frame(width: side, height: side)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("headerRow")) } action: { coverFrame = $0 }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: "鬼吹灯I-1-精绝古城")
                        .font(.system(size: 28, weight: .bold))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("headerRow")) } action: { titleFrame = $0 }
                    Text(verbatim: "周建龙").font(.system(size: 13))
                    Text(verbatim: "已听完 1/50 · 16:45:35").font(.system(size: 12))
                    Spacer(minLength: 10)
                    Color.green
                        .frame(width: 320, height: 32)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("headerRow")) } action: { actionsFrame = $0 }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .coordinateSpace(name: "headerRow")
            .frame(width: 960)
        )
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 260)
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(coverFrame.width, 164, accuracy: 0.5)
        XCTAssertEqual(coverFrame.height, 164, accuracy: 0.5)
        XCTAssertEqual(coverFrame.minY, titleFrame.minY, accuracy: 0.5)
        XCTAssertEqual(coverFrame.maxY, actionsFrame.maxY, accuracy: 0.5)

        let idleStatus = SpokenWordBookOfflineStatus(
            availability: .available,
            isEnabled: false,
            progress: .init(downloaded: 0, total: 50),
            waitingReason: nil,
            downloadedSongs: []
        )
        XCTAssertFalse(idleStatus.isInProgress)

        let activeStatus = SpokenWordBookOfflineStatus(
            availability: .available,
            isEnabled: true,
            progress: .init(downloaded: 3, total: 50),
            waitingReason: .expensiveNetwork,
            downloadedSongs: []
        )
        XCTAssertTrue(activeStatus.isInProgress)
        XCTAssertTrue(activeStatus.statusText.contains("3"))
        XCTAssertTrue(activeStatus.statusText.contains("50"))

        let completedStatus = SpokenWordBookOfflineStatus(
            availability: .available,
            isEnabled: true,
            progress: .init(downloaded: 50, total: 50),
            waitingReason: nil,
            downloadedSongs: []
        )
        XCTAssertFalse(completedStatus.isInProgress)
    }
}
