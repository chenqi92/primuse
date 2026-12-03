import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 首页在主线程上不再同步读目录:
/// - 「最近播放」(`recentlyPlayedSongs`)按类别筛 id 走按 id 读专用的连接,不排在连接池后面;结果与以前一致。
/// - 「接着听」的播客项(`PodcastResumeItem`)在后台经目录读接口算,答案与同步版逐项相同。
@MainActor
final class HomeReadsOffMainTests: IncomingRowsTwinTestCase {
    private func launchedLibrary(_ name: String, songs: [Song], setup: (MusicLibrary) throws -> Void = { _ in }) async throws
        -> MusicLibrary {
        let storage = try await fixtureDirectory(name, songs: songs, setup: setup)
        let library = await launch(storage, unloaded: true)
        try await waitUntilUsable(library)
        await library.waitForCatalogMirror()
        return library
    }

    /// 按这个先后播放过六首:三首音乐、一本书的一章、停用源里的一首歌与一集播客。
    private func recentFixture(_ prefix: String) throws -> (songs: [Song], setup: (MusicLibrary) throws -> Void) {
        let songs = Self.fixture(prefix: prefix)
        let order = ["blue-3", "book-1", "comp-2", "loose", "blueb-1", "pod-1"]
        return (songs, { library in
            for id in order { library.recordPlayback(of: "\(prefix)-\(id)") }
        })
    }

    func testRecentlyPlayedKeepsTheMusicRowsInPlaybackOrder() async throws {
        let prefix = "u4-recent"
        let (songs, setup) = try recentFixture(prefix)
        let library = try await launchedLibrary(prefix, songs: songs, setup: setup)
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        XCTAssertEqual(try catalog.contentKind(songID: "\(prefix)-book-1"), .spokenWord, "the book chapter is not music")

        // 最近放的在前;书的一章与停用源里的两首不算。
        let expected = ["loose", "comp-2", "blue-3"].map { "\(prefix)-\($0)" }
        XCTAssertEqual(library.recentlyPlayedSongs(limit: 6).map(\.id), expected)
        XCTAssertEqual(library.recentlyPlayedSongs(limit: 2).map(\.id), Array(expected.prefix(2)))
        XCTAssertTrue(library.recentlyPlayedSongs(limit: 0).isEmpty)
    }

    /// 连接池里的两条读连接都被长语句占着(整库遍历):主线程上的「最近播放」照样很快答完。
    /// 看门狗在八秒后放开占着的连接,免得出了问题测试整个挂住。
    func testRecentlyPlayedDoesNotWaitForThePooledReaders() async throws {
        let prefix = "u4-held"
        let (songs, setup) = try recentFixture(prefix)
        let library = try await launchedLibrary(prefix, songs: songs, setup: setup)
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)

        let readers = LibraryScale.maximumReaderCount
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<readers {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<readers {
            XCTAssertEqual(entered.wait(timeout: .now() + 10), .success, "both pooled readers are held")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<readers { release.signal() }
        }

        let started = ContinuousClock.now
        let recent = library.recentlyPlayedSongs(limit: 6)
        let elapsed = started.duration(to: .now)
        for _ in 0..<readers { release.signal() }

        XCTAssertEqual(recent.map(\.id), ["loose", "comp-2", "blue-3"].map { "\(prefix)-\($0)" })
        XCTAssertLessThan(elapsed, .seconds(4), "the main-thread read waited for a pooled reader")
    }

    // MARK: Podcast resume

    /// 一项的全部可见内容,两个版本逐项比。
    private func signature(_ items: [PodcastResumeItem]) -> [String] {
        items.map { item in
            let position = "\(item.position.position)/\(item.position.duration)@\(item.position.updatedAt.timeIntervalSince1970)"
            switch item.source {
            case .library(let song, let showID, let showTitle):
                return "library \(song.id) \(showID) \(showTitle) \(position)"
            case .subscription(let episode, let show):
                return "subscription \(episode.id) \(show.id) \(show.title) \(position)"
            }
        }
    }

    func testAsyncPodcastResumeEqualsTheSynchronousOne() async throws {
        let prefix = "u4-resume"
        let episodes = (1...3).map { index in
            Song(id: "\(prefix)-episode-\(index)", title: "Episode \(index)", albumTitle: "Daily Show",
                 artistName: "Host", trackNumber: index, duration: 1_800, fileFormat: .mp3,
                 filePath: "/Podcasts/Daily/\(index).mp3", sourceID: Self.sourceA, genre: "Podcast")
        }
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: episodes)
        await assertShadowMatches(library, "fixture")
        XCTAssertNotNil(library.readableCatalogReader, "the catalog is readable")

        let progress = SpokenWordStore(storeURL: directory.appendingPathComponent("\(prefix)-progress.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/rss"))
        let show = PodcastShow(id: "subscription", feedURL: url, title: "Subscribed", subscribedAt: date)
        let feedEpisode = PodcastEpisode(
            id: PodcastIdentity.episodeID(showID: show.id, guid: "one"),
            showID: show.id, guid: "one", title: "One", enclosureURL: url, firstSeenAt: date
        )
        func record(_ id: String, after seconds: TimeInterval) {
            progress.adoptServerProgress(songID: id, position: 45, duration: 240, isFinished: false,
                                         updatedAt: date.addingTimeInterval(seconds))
        }
        func subscription(_ id: String) -> (episode: PodcastEpisode, show: PodcastShow)? {
            id == feedEpisode.id ? (feedEpisode, show) : nil
        }
        func bothAnswers(_ limit: Int) async -> (blocking: [String], offMain: [String]?) {
            let sync = signature(
                PodcastResumeItem.recent(in: library, limit: limit, progress: progress, subscription: subscription)
            )
            let asynchronous = await PodcastResumeItem.recentOffMain(
                in: library, limit: limit, progress: progress, subscription: subscription
            )
            return (sync, asynchronous.map { signature($0) })
        }

        record(episodes[0].id, after: 20)
        record(feedEpisode.id, after: 25)
        record(episodes[1].id, after: 30)
        let all = await bothAnswers(3)
        XCTAssertEqual(all.blocking.count, 3, "two library episodes and one subscription episode: \(all.blocking)")
        XCTAssertEqual(all.offMain, all.blocking)
        let one = await bothAnswers(1)
        XCTAssertEqual(one.blocking.count, 1)
        XCTAssertEqual(one.offMain, one.blocking)
        let none = await bothAnswers(0)
        XCTAssertEqual(none.offMain, [])

        // 听完一集、整档归档、整档收起:两个版本同步变化。
        progress.markFinished(true, songIDs: [episodes[1].id])
        let finished = await bothAnswers(3)
        XCTAssertEqual(finished.blocking.count, 2)
        XCTAssertEqual(finished.offMain, finished.blocking)

        let resumeItems = PodcastResumeItem.recent(in: library, limit: 3, progress: progress, subscription: subscription)
        let showID = try XCTUnwrap(
            resumeItems.compactMap { item -> String? in
                if case .library(_, let showID, _) = item.source { return showID }
                return nil
            }.first
        )
        progress.setArchived(true, bookIDs: [showID])
        let archived = await bothAnswers(3)
        XCTAssertEqual(archived.blocking.count, 1, "only the subscription episode is left: \(archived.blocking)")
        XCTAssertEqual(archived.offMain, archived.blocking)
        progress.setArchived(false, bookIDs: [showID])

        library.updateDisabledSourceIDs([Self.sourceA, Self.sourceB])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let hidden = await bothAnswers(3)
        XCTAssertEqual(hidden.blocking.count, 1, "the library episodes are in a disabled source: \(hidden.blocking)")
        XCTAssertEqual(hidden.offMain, hidden.blocking)
    }

    /// 重新求值的条件:同步版观察到的那些值变了,键就变(位置、听完、归档,目录内容的修订号)。
    func testTheRefreshKeyChangesWhenWhatTheResumeCardReadsChanges() async throws {
        let prefix = "u4-key"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let progress = SpokenWordStore(storeURL: directory.appendingPathComponent("\(prefix)-progress.json"))
        let store = PodcastStore.shared
        let idle = PodcastResumeRefreshKey(library: library, progress: progress, store: store)
        XCTAssertEqual(idle, PodcastResumeRefreshKey(library: library, progress: progress, store: store))

        // 位置要够得上「值得记住」(`SpokenWordProgressPolicy.shouldRemember`):太靠前的位置不记,键自然不变。
        progress.adoptServerProgress(songID: "\(prefix)-ep", position: 45, duration: 240, isFinished: false,
                                     updatedAt: Date(timeIntervalSince1970: 2_000))
        let listened = PodcastResumeRefreshKey(library: library, progress: progress, store: store)
        XCTAssertNotEqual(listened, idle, "a new listening position")
        progress.markFinished(true, songIDs: ["\(prefix)-ep"])
        let finished = PodcastResumeRefreshKey(library: library, progress: progress, store: store)
        XCTAssertNotEqual(finished, listened, "marked finished")
        progress.setArchived(true, bookIDs: ["\(prefix)-show"])
        XCTAssertNotEqual(PodcastResumeRefreshKey(library: library, progress: progress, store: store), finished, "archived")
    }
}
