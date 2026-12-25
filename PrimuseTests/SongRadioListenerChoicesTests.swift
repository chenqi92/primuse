import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// #657：等服务器的那几十秒里，听的人照常用播放器。他删掉的不再回来，自己加的不丢，让它停下的不自己响起来。
final class SongRadioListenerChoicesTests: SongRadioTestCase {
    // MARK: - 先用别的推荐开始，服务器的晚到

    func testRemovedSongsDoNotComeBackWithTheLateAnswer() async throws {
        for mode in [SongRadioSource.automatic, .serverFirst] {
            // 接下来的三首、排在后面的一首、两处都有。
            for removed in [[0, 1, 2], [5], [0, 6]] {
                let fixture = try await makeFixture(mode, replies: [.songs([9, 4, 7, 12], after: 25)])
                let (player, _) = try await startWithStandIns(fixture)
                let upcoming = Array(player.queueEntries.dropFirst())
                XCTAssertGreaterThan(upcoming.count, 7)
                let gone = removed.map { upcoming[$0] }
                for entry in gone { remove(entry, from: player) }
                await answerLate(fixture, player)

                let queue = player.queue.map(\.id)
                let goneIDs = Set(gone.map(\.song.id))
                XCTAssertTrue(goneIDs.isDisjoint(with: queue), "\(mode) \(removed): a removed song came back")
                XCTAssertEqual(Set(queue).count, queue.count)
                let given = ["local-9", "local-4", "local-7", "local-12"].filter { !goneIDs.contains($0) }
                XCTAssertTrue(Set(given).isSubset(of: queue), "\(mode) \(removed)")
                // 剩下的照旧换掉，服务器的不排到几十首后面去。
                let first = try XCTUnwrap(given.compactMap { queue.firstIndex(of: $0) }.min())
                XCTAssertLessThan(first, 5, "\(mode) \(removed)")
                if mode == .serverFirst { XCTAssertEqual(Array(queue.dropFirst().prefix(given.count)), given) }
                XCTAssertTrue(player.queueEntries.contains { player.songRadioOrigin(for: $0) == .server })
                player.isLoading = false
            }
        }
    }

    func testHeardSongsThatWereClearedDoNotComeBackEither() async throws {
        for mode in [SongRadioSource.automatic, .serverFirst] {
            let fixture = try await makeFixture(mode, replies: [.songs([33, 34, 35], after: 25)])
            let (player, _) = try await startWithStandIns(fixture)
            advance(player, steps: 3)
            let heard = Set(player.queue.prefix(3).map(\.id))
            let playing = try XCTUnwrap(player.currentSong?.id)
            player.clearPlayedQueueEntries()
            await answerLate(fixture, player)

            let queue = player.queue.map(\.id)
            XCTAssertEqual(queue.first, playing)
            XCTAssertEqual(player.currentIndex, 0)
            XCTAssertTrue(heard.isDisjoint(with: queue), "\(mode): a song that was heard and cleared came back")
            XCTAssertEqual(Set(queue).count, queue.count)
            player.isLoading = false
        }
    }

    func testTheStopPointStaysWhereTheListenerPutIt() async throws {
        for mode in [SongRadioSource.automatic, .serverFirst] {
            let fixture = try await makeFixture(mode, replies: [.songs([9, 4, 7, 12], after: 25)])
            let (player, _) = try await startWithStandIns(fixture)
            let marked = player.queueEntries[3]
            player.toggleStopAfterQueueEntry(marked.id)
            await answerLate(fixture, player)

            XCTAssertEqual(player.queueStopAfterEntryID, marked.id)
            XCTAssertEqual(player.queueEntries.firstIndex(where: { $0.id == marked.id }), 3, "\(mode)")
            XCTAssertEqual(player.queue.filter { $0.id == marked.song.id }.count, 1)
            XCTAssertTrue(player.queueEntries.contains { player.songRadioOrigin(for: $0) == .server })
            // 放到那一首真的停下，不是悄悄放过去。
            advance(player, steps: 3)
            XCTAssertEqual(player.currentSong?.id, marked.song.id)
            XCTAssertTrue(player.stopForTrackEndIfNeeded())
            XCTAssertTrue(player.isAtTrackEnd)
        }
    }

    func testTheServerDoesNotBringBackWhatWasClearedWhenItContinues() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([1, 5, 6], after: 8)])
        let player = try makePlayer(fixture)
        await startRadio(.serverOnly, with: Array(fixture.songs[0...3]), on: player)
        advance(player, steps: 2)
        player.scheduleAutoContinuationIfNeeded()
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        player.clearPlayedQueueEntries()
        await answerLate(fixture, player, at: 8)
        XCTAssertEqual(player.queue.map(\.id), ["local-2", "local-3", "local-5", "local-6"])
        player.isLoading = false
    }

    // MARK: - 等的时候自己加的歌

    func testSongsQueuedWhileWaitingPlayBeforeTheRecommendations() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([3, 1, 2], after: 25)])
        let songs = fixture.songs
        let player = try makePlayer(fixture)
        player.setQueue([songs[0], songs[20], songs[21]])
        player.currentSong = songs[0]
        player.isLoading = true
        try await startAndWait(for: fixture, on: player) {
            player.insertNextInQueue([songs[30]])
            player.appendToQueue([songs[31], songs[1]])
        }
        // 他加的接在正在放的后面，服务器也推荐的那一首（1）只留他加的那一份；原来的队列让给电台。
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-30", "local-31", "local-1", "local-3", "local-2"])
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertEqual(
            player.queueEntries.map { player.songRadioOrigin(for: $0) }, [nil, nil, nil, nil, .server, .server]
        )
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
        player.isLoading = false
    }

    func testAQueuedSongThatIsAlreadyPlayingGoesOn() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([3, 2], after: 25)])
        let songs = fixture.songs
        let player = try makePlayer(fixture)
        player.setQueue([songs[0], songs[20]])
        player.currentSong = songs[0]
        player.isLoading = true
        try await startAndWait(for: fixture, on: player) {
            player.insertNextInQueue([songs[30], songs[31]])
            advance(player)
        }
        XCTAssertEqual(player.currentSong?.id, "local-30")
        XCTAssertEqual(player.queue.map(\.id), ["local-30", "local-31", "local-3", "local-2"])
        player.isLoading = false
    }

    func testQueuedSongsKeepTheirOrderWhenShuffleWasOn() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([33, 34], after: 25)])
        let songs = fixture.songs
        let player = try makePlayer(fixture)
        player.setQueue(Array(songs[0...9]))
        player.currentSong = songs[0]
        player.isLoading = true
        player.shuffleEnabled = true
        try await startAndWait(for: fixture, on: player) {
            player.appendToQueue([songs[31]])
            player.insertNextInQueue([songs[30]])
        }
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-30", "local-31", "local-33", "local-34"])
        XCTAssertFalse(player.shuffleEnabled)
        player.isLoading = false
    }

    func testSongsTheAppAddedItselfMakeWay() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([33, 34], after: 25)])
        let songs = fixture.songs
        let player = try makePlayer(fixture)
        player.setQueue([songs[0]])
        player.currentSong = songs[0]
        player.isLoading = true
        try await startAndWait(for: fixture, on: player) {
            XCTAssertTrue(player.appendAutoContinuation(songs: [songs[11], songs[12]]))
            player.appendToQueue([songs[31]])
        }
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-31", "local-33", "local-34"])
        player.isLoading = false
    }

    func testQueueingIntoAnEmptyQueueIsNotANewChoice() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let songs = fixture.songs
        // 什么也没放：从列表里点了电台，等的时候又点了「下一首播放」。
        let idle = try makePlayer(fixture)
        let tapped = SongRadioStartPoint(seed: songs[0], on: idle)
        idle.insertNextInQueue([songs[30]])
        XCTAssertEqual(idle.queue.map(\.id), ["local-30"])
        XCTAssertEqual(tapped.placement(on: idle), .fromSeed)
        // 真的另外放了别的，还是不抢。
        idle.setQueue([songs[5], songs[6]])
        XCTAssertEqual(tapped.placement(on: idle), .superseded)

        // 清空了队列，正在放的接着放：加的那一首照样接在它后面。
        let player = try makePlayer(fixture)
        player.currentSong = songs[0]
        player.isLoading = true
        let start = SongRadioStartPoint(seed: songs[0], on: player)
        player.insertNextInQueue([songs[30]])
        let installed = await radio(fixture).play(on: player, from: start)
        XCTAssertTrue(installed)
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-30", "local-7", "local-8"])
        XCTAssertEqual(Set(player.queueEntries.map(\.id)).count, 4)
        player.isLoading = false
    }

    // MARK: - 让它停下了，就不自己响起来

    func testAStopThatWasAskedForIsNotTheEndOfTheQueue() async throws {
        enum Stop: CaseIterable { case sleep, stopPoint, playOnce, trackByTrack }
        for stop in Stop.allCases {
            let fixture = try await makeFixture(.serverOnly)
            let player = try playing(3, then: 4, fixture)
            let seedEntry = player.queueEntries[0].id
            let start = SongRadioStartPoint(seed: fixture.songs[3], on: player)
            switch stop {
            case .sleep:
                player.scheduleSleepAtTrackEnd()
                await finishTrack(player)
            case .stopPoint:
                player.toggleStopAfterQueueEntry(seedEntry)
                await finishTrack(player)
            case .playOnce:
                player.repeatBehavior = .playOnce
                await finishTrack(player)
            case .trackByTrack:
                player.repeatBehavior = .trackByTrack
                await finishTrack(player)
            }
            XCTAssertTrue(player.isAtTrackEnd, "\(stop)")
            // 停止点和「逐首播放」停下时下一首已经就位，另外两样停在放完的这首上。
            let standing = try XCTUnwrap(player.currentSong?.id)
            XCTAssertEqual(standing, stop == .stopPoint || stop == .trackByTrack ? "local-4" : "local-3")

            let installed = await radio(fixture, seed: 3).play(on: player, from: start)
            XCTAssertTrue(installed)
            XCTAssertFalse(player.isPlaying, "\(stop)")
            XCTAssertFalse(player.isLoading, "\(stop)")
            XCTAssertEqual(player.currentSong?.id, standing)
            XCTAssertEqual(player.currentIndex, 0)
            XCTAssertEqual(player.queue.map(\.id), [standing, "local-7", "local-8"], "\(stop)")
            // 等的时候才开的「每首播完都停」留着。
            let expected: RepeatBehavior = stop == .playOnce ? .playOnce : stop == .trackByTrack ? .trackByTrack : .off
            XCTAssertEqual(player.repeatBehavior, expected)
            player.repeatBehavior = .off
        }
    }

    func testTheOneByOneModeThatWasAlreadyOnStopsTooAndThenEnds() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try playing(3, then: nil, fixture)
        player.repeatBehavior = .playOnce
        let start = SongRadioStartPoint(seed: fixture.songs[3], on: player)
        await finishTrack(player)
        let installed = await radio(fixture, seed: 3).play(on: player, from: start)
        XCTAssertTrue(installed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.queue.map(\.id), ["local-3", "local-7", "local-8"])
        XCTAssertEqual(player.repeatBehavior, .off, "starting a radio leaves that mode, as before")
    }

    func testAQueueThatSimplyRanOutGoesOnAloud() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try playing(3, then: nil, fixture)
        player.playbackSettings.autoContinueSimilarEnabled = false
        let start = SongRadioStartPoint(seed: fixture.songs[3], on: player)
        await finishTrack(player)
        XCTAssertTrue(player.isAtTrackEnd)
        XCTAssertEqual(start.placement(on: player), .fromFirstRecommendation)
    }

    func testARadioFromAListStaysQuietAfterAPause() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try playing(3, then: 4, fixture)
        let start = SongRadioStartPoint(seed: fixture.songs[0], on: player)
        player.insertNextInQueue([fixture.songs[30]])
        player.pause()
        let pausedEntry = player.queueEntries[0].id
        XCTAssertEqual(start.placement(on: player), .behindCurrentSong)
        let installed = await radio(fixture).play(on: player, from: start)
        XCTAssertTrue(installed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoading)
        // 停着的那首原样停着，后面是他加的，再是整台电台（起始歌曲还没放过）。
        XCTAssertEqual(player.currentSong?.id, "local-3")
        XCTAssertEqual(player.queueEntries[0].id, pausedEntry)
        XCTAssertEqual(player.queue.map(\.id), ["local-3", "local-30", "local-0", "local-7", "local-8"])
        XCTAssertNil(player.songRadioOrigin(for: player.queueEntries[2]))
        XCTAssertEqual(player.songRadioOrigin(for: player.queueEntries[3]), .server)
    }

    /// 从列表里点的，平时歌一响就是回执。没有出声、只排好了队的要说一声。
    func testARadioFromAListThatIsOnlyQueuedSaysSo() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let toasts = PMToastPresenter()
        let made = radio(fixture)
        let starter = SongRadioStarter(toasts: toasts) { _, _, _ in .ready(made) }

        // 点的就是正在起播的那首：接着放，不多说。
        let loading = try makePlayer(fixture)
        loading.currentSong = fixture.songs[0]
        loading.isLoading = true
        starter.start(from: fixture.songs[0], in: fixture.library, on: loading)
        try await waitUntil { loading.installedSongRadio != nil }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(toasts.current)
        loading.isLoading = false

        let paused = try playing(3, then: 4, fixture)
        starter.start(from: fixture.songs[0], in: fixture.library, on: paused)
        paused.pause()
        try await waitUntil { toasts.current != nil }
        XCTAssertFalse(paused.isPlaying)
        // 起始歌曲和两首推荐都排在停着的这首后面。
        XCTAssertEqual(paused.queue.map(\.id), ["local-3", "local-0", "local-7", "local-8"])
        let upNext = String(format: String(localized: "song_radio_started_format"), 3)
        XCTAssertEqual(toasts.current?.item.message, upNext)
    }

    func testOnlyWhatHappenedWhileWaitingKeepsTheRadioQuiet() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let seed = fixture.songs[0]

        // 点之前就停着：点电台就是要它放。点了以后放了又停，才是要它安静。
        let player = try playing(3, then: 4, fixture)
        player.pause()
        var start = SongRadioStartPoint(seed: seed, on: player)
        XCTAssertEqual(start.placement(on: player), .fromSeed)
        player.registerPlayIntent()
        player.isPlaying = true
        player.pause()
        XCTAssertEqual(start.placement(on: player), .behindCurrentSong)

        // 放着放着出错停下的，不是人让它停的。
        let failing = try playing(3, then: 4, fixture)
        start = SongRadioStartPoint(seed: seed, on: failing)
        failing.suspendPlaybackAfterFailure(reason: "test", message: "The fixture failed")
        XCTAssertEqual(start.placement(on: failing), .fromSeed)

        // 等的时候说好放完这首就停：还在放的这首不打断。点之前就说好的，点电台照样马上换过去。
        let sleepy = try playing(3, then: 4, fixture)
        start = SongRadioStartPoint(seed: seed, on: sleepy)
        XCTAssertEqual(start.placement(on: sleepy), .fromSeed)
        sleepy.scheduleSleepAtTrackEnd()
        XCTAssertEqual(start.placement(on: sleepy), .behindCurrentSong)
        XCTAssertEqual(SongRadioStartPoint(seed: seed, on: sleepy).placement(on: sleepy), .fromSeed)

        // 整个停掉了，电台也不要了。
        let stopped = try playing(3, then: 4, fixture)
        start = SongRadioStartPoint(seed: seed, on: stopped)
        stopped.stop()
        XCTAssertEqual(start.placement(on: stopped), .superseded)
    }
}

private extension SongRadioListenerChoicesTests {
    /// 从正在放的这首点「歌曲电台」，服务器 25 秒才答复；`meanwhile` 是等的时候听的人做的事。
    func startAndWait(
        for fixture: Fixture, on player: AudioPlayerService, meanwhile: () -> Void
    ) async throws {
        let starter = makeStarter(fixture)
        starter.start(from: fixture.songs[0], in: fixture.library, on: player)
        try await passStandInWait(fixture, answerDue: 25)
        meanwhile()
        XCTAssertNil(player.installedSongRadio)
        fixture.clock.advance(to: 25)
        try await waitUntil { player.installedSongRadio != nil }
    }

    /// 服务器已经答复的一台。
    func radio(_ fixture: Fixture, seed: Int = 0) -> SongRadioQueue {
        SongRadioQueue(songs: [fixture.songs[seed], fixture.songs[7], fixture.songs[8]], context: .init(
            source: .serverOnly, origins: ["local-7": .server, "local-8": .server], run: UUID()
        ))
    }

    /// 正在放第 `index` 首，后面排着 `next`。
    func playing(_ index: Int, then next: Int?, _ fixture: Fixture) throws -> AudioPlayerService {
        let player = try makePlayer(fixture)
        player.repeatBehavior = .off
        player.setQueue([fixture.songs[index]] + (next.map { [fixture.songs[$0]] } ?? []))
        player.currentSong = fixture.songs[index]
        player.playID = UUID()
        player.registerPlayIntent()
        player.isPlaying = true
        return player
    }

    /// 正在放的这首自然放完。
    func finishTrack(_ player: AudioPlayerService) async {
        guard let song = player.currentSong else { return XCTFail("Nothing is playing") }
        let ticket = player.beginAutomaticAdvanceTransport(itemID: song.id, reason: "test")
        await player.handleTrackEnd(advanceTicket: ticket, trigger: "test", transportIsActive: true)
    }
}
