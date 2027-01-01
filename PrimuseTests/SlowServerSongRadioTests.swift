import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// #657：Navidrome 头一次替一首歌找相似歌曲要十几秒到半分钟。App 等得到、随时能取消、同时只问一次，
/// 等的时候歌照放；自动和服务器优先先用别的推荐开始，服务器的到了再换进来。
final class SlowServerSongRadioTests: SongRadioTestCase {
    // MARK: - 人点的：等得到

    func testServerOnlyRadioWaitsForAColdServer() async throws {
        for delay in [8.0, 25.0] {
            let fixture = try await makeFixture(.serverOnly, replies: [.songs([3, 1, 2], after: delay)])
            let explained = Counter()
            let answer = ask(fixture, explained: explained)
            try await fixture.clock.waitForSleep(at: 4)
            XCTAssertEqual(explained.value, 0, "a quick server needs no explanation")
            try await passStandInWait(fixture, answerDue: delay)
            try await waitUntil { explained.value == 1 }
            fixture.clock.advance(to: delay)

            let radio = try await ready(answer)
            XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-3", "local-1", "local-2"])
            XCTAssertEqual(radio.context.origins, ["local-1": .server, "local-2": .server, "local-3": .server])
            XCTAssertNil(radio.late)
            XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
            XCTAssertEqual(fixture.server.received("getSimilarSongs"), 0)
            XCTAssertEqual(fixture.server.cutOff, 0)
        }
    }

    func testAFirstTryCutOffIsAskedOnceMoreWithoutTheListenerDoingAnything() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.silence, .songs([2, 1], after: 3)])
        let answer = ask(fixture)
        try await passStandInWait(fixture)
        try await cutOffAttempt(1, at: 50, fixture)
        try await fixture.clock.waitForSleep(at: 53)
        fixture.clock.advance(to: 53)

        let radio = try await ready(answer)
        XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-2", "local-1"])
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 2)
        XCTAssertEqual(fixture.server.received("getSimilarSongs"), 0, "silence is no reason to try the older endpoint")
        try await waitUntil { fixture.server.cutOff == 1 }
    }

    func testAServerThatNeverAnswersIsReportedInsteadOfNoMatches() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.silence, .silence])
        let answer = ask(fixture)
        try await passStandInWait(fixture)
        try await cutOffAttempt(1, at: 50, fixture)
        try await cutOffAttempt(2, at: 100, fixture)
        let silent = await answer.value
        guard case .serverDidNotAnswer = silent else { return XCTFail("Expected no answer, got \(silent)") }
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 2)

        let empty = try await makeFixture(.serverOnly, replies: [.songs([], after: 0)])
        let nothing = await ask(empty).value
        guard case .nothingSimilar = nothing else { return XCTFail("Expected an empty answer, got \(nothing)") }
        XCTAssertEqual(empty.server.received("getSimilarSongs2"), 1)
        XCTAssertEqual(empty.server.received("getSimilarSongs"), 0, "Navidrome runs the same search for both endpoints")
    }

    func testAServerThatCannotBeReachedIsNotCalledNothingSimilar() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([1], after: 0)])
        let sourceID = fixture.songs[0].sourceID
        let unreachable = await fixture.manager.playbackSourceEndpointsAreUnavailable(
            sourceID: sourceID, probe: { _ in throw URLError(.cannotConnectToHost) }
        )
        XCTAssertTrue(unreachable)
        let silent = await ask(fixture).value
        guard case .serverDidNotAnswer = silent else { return XCTFail("Expected no answer, got \(silent)") }
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 0, "nothing is sent to an address known to be out of reach")

        // 还有别的推荐可用的，照样马上开始。
        fixture.defaults.set(SongRadioSource.serverFirst.rawValue, forKey: SongRadioSource.defaultsKey)
        let local = try await ready(ask(fixture))
        XCTAssertNil(local.late)
        XCTAssertTrue(local.context.origins.values.allSatisfy { $0 == .local })

        // 人自己切到了离线：不是服务器没答复。
        fixture.manager.setSourceManuallyOffline(true, sourceID: sourceID)
        let request = await fixture.manager.requestServerSimilarSongs(for: fixture.songs[0], limit: 5)
        XCTAssertNil(request)
    }

    func testCancellingEndsTheRequestAtOnce() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([1], after: 25)])
        let answer = ask(fixture)
        try await passStandInWait(fixture)
        answer.cancel()
        let result = await answer.value
        guard case .cancelled = result else { return XCTFail("Expected the wait to end, got \(result)") }
        try await waitUntil { fixture.server.cutOff == 1 }
        XCTAssertEqual(fixture.manager.similarSongRequests.pendingCount, 0)
    }

    func testThePhoneAndTheCarShareOneRequest() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([1, 2], after: 25)])
        let phone = ask(fixture)
        let car = ask(fixture)
        try await fixture.clock.waitForSleep(at: 4, count: 2)
        try await fixture.clock.waitForSleep(at: 25)
        fixture.clock.advance(to: 4)
        phone.cancel()
        let left = await phone.value
        guard case .cancelled = left else { return XCTFail("Expected the first wait to end, got \(left)") }
        fixture.clock.advance(to: 25)
        let radio = try await ready(car)
        XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-1", "local-2"])
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
        XCTAssertEqual(fixture.server.cutOff, 0)
    }

    func testSiriGivesUpEarlyAndTheNextAskGetsTheAnswerAtOnce() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([2, 3], after: 25)])
        let voice = ask(fixture, waits: .siri)
        try await passStandInWait(fixture, answerDue: 25)
        try await fixture.clock.waitForSleep(at: 5)
        fixture.clock.advance(to: 5)
        let spoken = await voice.value
        guard case .serverDidNotAnswer = spoken else { return XCTFail("Siri cannot wait for the server, got \(spoken)") }
        XCTAssertEqual(fixture.manager.similarSongRequests.pendingCount, 1, "the request goes on")
        fixture.clock.advance(to: 25)
        try await waitUntil { fixture.manager.similarSongRequests.pendingCount == 0 }

        let radio = try await ready(ask(fixture, waits: .siri))
        XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-2", "local-3"])
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
    }

    // MARK: - 先开始，服务器的推荐到了再换

    func testServerFirstStartsWithLocalSongsAndTakesInTheLateAnswer() async throws {
        let fixture = try await makeFixture(.serverFirst, replies: [.songs([9, 4, 7], after: 25)])
        let explained = Counter()
        let (player, radio) = try await startWithStandIns(fixture, explained: explained)
        XCTAssertEqual(explained.value, 0, "music starts, there is nothing to wait for")
        XCTAssertGreaterThan(radio.songs.count, 5)
        XCTAssertTrue(radio.context.origins.values.allSatisfy { $0 == .local })
        XCTAssertEqual(player.queue.map(\.id), radio.songs.map(\.id))

        // 放到第二首，人自己又加了一首，这时服务器才答复。
        advance(player)
        let own = song(id: "own", index: 900, sourceID: "elsewhere")
        player.appendToQueue([own])
        let heard = player.queue.prefix(2).map(\.id)
        await answerLate(fixture, player)

        let queue = player.queue.map(\.id)
        let expected = ["local-9", "local-4", "local-7"].filter { !heard.contains($0) }
        XCTAssertEqual(Array(queue.prefix(2)), heard, "what was heard and what is playing stay")
        XCTAssertEqual(player.currentSong?.id, heard.last)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(Array(queue.dropFirst(2).prefix(expected.count)), expected)
        XCTAssertEqual(queue.last, own.id, "the listener's own song stays where it was")
        XCTAssertEqual(Set(queue).count, queue.count)
        for entry in player.queueEntries.dropFirst(2).prefix(expected.count) {
            XCTAssertEqual(player.songRadioOrigin(for: entry), .server)
            XCTAssertFalse(player.isAutoContinuationEntry(entry))
        }
        XCTAssertGreaterThan(queue.count, 2 + expected.count + 1, "local songs still fill the rest")
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
        player.isLoading = false
    }

    func testALateAnswerLeavesARearrangedQueueAlone() async throws {
        let fixture = try await makeFixture(.serverFirst, replies: [.songs([9, 4], after: 25)])
        let (player, _) = try await startWithStandIns(fixture)
        // 人把最后一首提到了下一首。
        let last = try XCTUnwrap(player.queue.last)
        player.insertNextInQueue([last])
        let arranged = player.queue.map(\.id)
        await answerLate(fixture, player)
        XCTAssertEqual(Array(player.queue.map(\.id).prefix(arranged.count)), arranged)
        player.isLoading = false
    }

    func testALateAnswerJoinsAShuffledRoundWithoutReshufflingIt() async throws {
        let fixture = try await makeFixture(.serverFirst, replies: [.songs([33, 34, 35], after: 25)])
        let (player, _) = try await startWithStandIns(fixture)
        player.shuffleEnabled = true
        advance(player, steps: 2)
        // 人挑了排在最后的那首「下一首播放」。
        let chosen = try XCTUnwrap(player.upcomingQueueEntries.last).entry.song
        player.insertNextInQueue([chosen])
        let played = player.playedQueueEntries.map(\.entry.song.id)
        let playing = try XCTUnwrap(player.currentSong?.id)
        XCTAssertEqual(played.count, 2)
        await answerLate(fixture, player)

        XCTAssertEqual(player.playedQueueEntries.map(\.entry.song.id), played)
        XCTAssertEqual(player.queuedSong(at: player.currentIndex)?.id, playing)
        XCTAssertEqual(player.nextSongInQueue()?.id, chosen.id, "the listener's choice still comes next")
        let queued = player.queue.map(\.id)
        XCTAssertTrue(Set(queued).isSuperset(of: ["local-33", "local-34", "local-35"]))
        XCTAssertEqual(Set(queued).count, queued.count)
        XCTAssertEqual(player.shuffledIndices.sorted(), Array(player.queueEntries.indices), "every song has one turn")
        player.isLoading = false
    }

    func testANewQueueEndsTheWaitForTheOldRadio() async throws {
        let fixture = try await makeFixture(.serverFirst, replies: [.songs([9, 4], after: 25)])
        let (player, _) = try await startWithStandIns(fixture)
        XCTAssertNotNil(player.installedSongRadio?.serverLink.waiting)

        player.setQueue([fixture.songs[0], fixture.songs[5]])
        XCTAssertNil(player.installedSongRadio)
        try await waitUntil { fixture.server.cutOff == 1 }
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-5"])
        player.isLoading = false
    }

    // MARK: - 等的时候歌放完了，或者人另外点了别的

    func testASeedThatEndedMeanwhileIsNotPlayedAgain() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let songs = fixture.songs
        let radio = SongRadioQueue(songs: [songs[0], songs[7], songs[1], songs[8]], context: .init(
            source: .serverOnly, origins: ["local-7": .server, "local-1": .server, "local-8": .server], run: UUID()
        ))
        let player = try makePlayer(fixture)
        player.setQueue([songs[0], songs[1], songs[2]])
        player.currentSong = songs[0]
        let start = SongRadioStartPoint(seed: songs[0], on: player)

        // 原来的队列走到了下一首：它放完，电台接在后面。
        advance(player)
        player.isLoading = true
        XCTAssertEqual(start.placement(on: player), .afterCurrentSong)
        let installed = await radio.play(on: player, from: start)
        XCTAssertTrue(installed)
        XCTAssertEqual(player.queue.map(\.id), ["local-1", "local-7", "local-8"])
        XCTAssertEqual(player.currentSong?.id, "local-1")
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertEqual(player.songRadioOrigin(for: player.queueEntries[1]), .server)
        player.isLoading = false
    }

    func testAQueueThatRanOutGoesOnWithTheFirstRecommendation() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try makePlayer(fixture)
        player.setQueue([fixture.songs[0]])
        player.currentSong = fixture.songs[0]
        let start = SongRadioStartPoint(seed: fixture.songs[0], on: player)
        XCTAssertEqual(start.placement(on: player), .fromSeed)
        player.isAtTrackEnd = true
        XCTAssertEqual(start.placement(on: player), .fromFirstRecommendation)
        // 点的时候就已经停在队尾：照旧从起始歌曲开始。
        XCTAssertEqual(SongRadioStartPoint(seed: fixture.songs[0], on: player).placement(on: player), .fromSeed)
        player.isAtTrackEnd = false
    }

    func testWhateverTheListenerStartedMeanwhileIsNotReplaced() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let songs = fixture.songs
        let radio = SongRadioQueue(songs: [songs[0], songs[7]], context: .init(
            source: .serverOnly, origins: ["local-7": .server], run: UUID()
        ))
        let player = try makePlayer(fixture)
        player.setQueue([songs[0], songs[1]])
        player.currentSong = songs[0]
        let start = SongRadioStartPoint(seed: songs[0], on: player)
        player.setQueue([songs[3], songs[4]])
        let installed = await radio.play(on: player, from: start)
        XCTAssertFalse(installed)
        XCTAssertEqual(player.queue.map(\.id), ["local-3", "local-4"])
    }

    func testAPauseMeanwhileStaysAPause() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let songs = fixture.songs
        let radio = SongRadioQueue(songs: [songs[0], songs[7]], context: .init(
            source: .serverOnly, origins: ["local-7": .server], run: UUID()
        ))
        let player = try makePlayer(fixture)
        player.setQueue([songs[0], songs[1]])
        player.currentSong = songs[0]
        player.isPlaying = true
        let start = SongRadioStartPoint(seed: songs[0], on: player)
        player.isPlaying = false
        let pausedEntry = try XCTUnwrap(player.queueEntries.first).id
        let installed = await radio.play(on: player, from: start)
        XCTAssertTrue(installed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-7"])
        XCTAssertEqual(player.queueEntries.first?.id, pausedEntry, "the paused song keeps its place")
    }

    // MARK: - 电台快放完时在后台接着要

    func testTheLastSongEndsBeforeTheServerAnswers() async throws {
        let fixture = try await makeFixture(.serverFirst, replies: [.songs([30, 31, 1], after: 25)])
        let player = try makePlayer(fixture)
        await startRadio(.serverFirst, with: Array(fixture.songs[0...2]), on: player)
        XCTAssertNil(player.installedSongRadio?.serverLink.waiting, "two songs are still ahead")

        // 剩最后一首没放时就去问，同一首放着的时候只问一次。
        advance(player)
        player.scheduleAutoContinuationIfNeeded()
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        XCTAssertEqual(fixture.server.seeds, ["remote-2"])
        XCTAssertEqual(player.queueCount, 3)
        player.scheduleAutoContinuationIfNeeded()

        // 最后一首开始，服务器还没答复：曲库里相似的先接上，这首放完不用等。
        advance(player)
        player.scheduleAutoContinuationIfNeeded()
        await player.autoContinuationTask?.value
        XCTAssertGreaterThan(player.queueCount, 4)
        XCTAssertNotNil(player.nextSongInQueue())
        advance(player)
        let playing = try XCTUnwrap(player.currentSong)
        await answerLate(fixture, player)

        XCTAssertEqual(player.currentSong?.id, playing.id)
        XCTAssertEqual(player.queuedSong(at: player.currentIndex)?.id, playing.id)
        let upcoming = player.queueEntries.dropFirst(player.currentIndex + 1)
        let expected = ["local-30", "local-31"].filter { $0 != playing.id }
        XCTAssertEqual(upcoming.prefix(expected.count).map(\.song.id), expected, "a song already heard does not come back")
        for entry in upcoming.prefix(expected.count) {
            XCTAssertEqual(player.songRadioOrigin(for: entry), .server)
            XCTAssertTrue(player.isAutoContinuationEntry(entry))
        }
        XCTAssertGreaterThan(upcoming.count, expected.count, "the local songs follow when the server gave only a few")
        XCTAssertEqual(Set(player.queue.map(\.id)).count, player.queueCount)
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
        player.isLoading = false
    }

    func testAServerOnlyRadioGoesOnWithTheServerAndNeverWithLocalSongs() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([5, 1, 6], after: 8), .silence])
        let player = try makePlayer(fixture)
        await startRadio(.serverOnly, with: Array(fixture.songs[0...1]), on: player)
        XCTAssertNil(player.autoContinuationTask)
        await answerLate(fixture, player, at: 8)
        XCTAssertEqual(player.queue.map(\.id), ["local-0", "local-1", "local-5", "local-6"])
        XCTAssertTrue(player.queueEntries.dropFirst().allSatisfy { player.songRadioOrigin(for: $0) == .server })

        // 再到快放完时服务器一声不吭：队列照旧到头为止。
        advance(player, steps: 3)
        player.scheduleAutoContinuationIfNeeded()
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 2 }
        await player.awaitAutoContinuationAtQueueEnd()
        XCTAssertNil(player.nextSongInQueue())
        XCTAssertEqual(player.queueCount, 4)
        player.isLoading = false
    }

    func testTheServerIsNotAskedToContinueWhenThatIsSwitchedOff() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.songs([5, 6], after: 8)])
        let start = Array(fixture.songs[0...1])
        let player = try makePlayer(fixture)
        player.playbackSettings.autoContinueSimilarEnabled = false
        await startRadio(.serverOnly, with: start, on: player)
        XCTAssertNil(player.installedSongRadio?.serverLink.waiting)

        // 自动模式的电台照旧用曲库里相似的接着放，不多问服务器。
        player.playbackSettings.autoContinueSimilarEnabled = true
        await startRadio(.automatic, with: start, on: player)
        XCTAssertNil(player.installedSongRadio?.serverLink.waiting)
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 0)

        // 等的时候关掉：答复到了也不再接。
        await startRadio(.serverOnly, with: start, on: player)
        XCTAssertNotNil(player.installedSongRadio?.serverLink.waiting)
        player.playbackSettings.autoContinueSimilarEnabled = false
        await answerLate(fixture, player, at: 8)
        XCTAssertEqual(player.queue.map(\.id), start.map(\.id))
        player.isLoading = false
    }

    // MARK: - 连接器

    func testOlderServersStillFallBackToTheOlderEndpoint() async throws {
        let fixture = try await makeFixture(
            .serverOnly, serverType: "airsonic", replies: [.status(404), .songs([2, 1], after: 0)]
        )
        let radio = try await ready(ask(fixture))
        XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-2", "local-1"])
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1)
        XCTAssertEqual(fixture.server.received("getSimilarSongs"), 1)
    }

    func testARefusalInTheBodyIsAnAnswer() async throws {
        let older = try await makeFixture(
            .serverOnly, serverType: "airsonic", replies: [.refusal, .songs([2, 1], after: 0)]
        )
        let radio = try await ready(ask(older))
        XCTAssertEqual(radio.songs.map(\.id), ["local-0", "local-2", "local-1"])
        XCTAssertEqual(older.server.received("getSimilarSongs"), 1)

        let navidrome = try await makeFixture(.serverOnly, replies: [.refusal])
        let nothing = await ask(navidrome).value
        guard case .nothingSimilar = nothing else { return XCTFail("Expected an empty answer, got \(nothing)") }
    }

    func testOnlyARealReplyCountsAsAnAnswer() {
        let cut = ScraperError.networkError(CleartextHTTPExchangeFailure.closedBeforeResponse.diagnosticDescription)
        let silent: [any Error] = [
            cut, SourceError.timeout, SourceError.connectionFailed("No route is left"), URLError(.timedOut),
            URLError(.secureConnectionFailed), HTTPResponseFailure(statusCode: 504), CancellationError()
        ]
        for error in silent { XCTAssertTrue(SimilarSongsReply.gotNoAnswer(error), "\(error)") }
        let answered: [any Error] = [
            SourceError.authenticationFailed, SourceConnectionTerminalError(message: "The account is locked"),
            HTTPResponseFailure(statusCode: 404), SubsonicHTTPStatusError(statusCode: 501),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Not JSON"))
        ]
        for error in answered { XCTAssertFalse(SimilarSongsReply.gotNoAnswer(error), "\(error)") }

        XCTAssertTrue(SimilarSongsReply.deservesAnotherTry(cut))
        XCTAssertTrue(SimilarSongsReply.deservesAnotherTry(URLError(.networkConnectionLost)))
        for error in answered + [SourceError.timeout, SourceError.connectionFailed("No route is left")] {
            XCTAssertFalse(SimilarSongsReply.deservesAnotherTry(error), "\(error)")
        }
    }

    func testACutPlainHTTPExchangeIsAskedOnceMore() async throws {
        let cut = ScraperError.networkError(CleartextHTTPExchangeFailure.closedBeforeResponse.diagnosticDescription)
        let tries = Tries()
        let board = ServerSimilarSongsRequest.board()
        let key = ServerSimilarSongsRequest.Key(sourceID: "plain", songPath: "/songs/remote-0.mp3", limit: 5)
        let ticket = board.ask(key) {
            guard await tries.next() > 1 else { throw cut }
            return [ServerSimilarSong(id: "remote-1")]
        }
        let answer = try await ticket.answer()
        XCTAssertEqual(answer.map(\.id), ["remote-1"])
        let count = await tries.count
        XCTAssertEqual(count, 2)
    }

    func testSourcesWithTwoAddressesKeepTheServerRecommendations() async throws {
        for type in [MusicSourceType.navidrome, .subsonic, .airsonic, .gonic, .jellyfin, .emby] {
            let source = MusicSource(
                id: UUID().uuidString, name: "Two addresses", type: type,
                connectionConfiguration: SourceConnectionConfiguration(
                    localEndpoint: .init(host: "lan.invalid", port: 4533, useSsl: false),
                    publicEndpoint: .init(host: "public.invalid", port: 443, useSsl: true)
                )
            )
            let stub = SimilarSongsStubConnector(sourceID: source.id)
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in stub })
            let connector = manager.connector(for: source)
            XCTAssertFalse(connector is SimilarSongsStubConnector, "\(type)")
            XCTAssertTrue(connector is any ServerSimilarSongsConnector, "\(type)")
        }

        let router = SourceConnectionRouter(sourceID: UUID().uuidString, candidates: [
            .init(kind: .localAddress, endpoint: nil, connector: SimilarSongsStubConnector(sourceID: "lan"))
        ], runtime: SourceConnectionRuntime()) { _ in }
        let routed = RoutedSubsonicConnector(
            sourceID: "routed", routing: router, routedSupportsSidecarWriting: false, routedPreferredDeleteBatchSize: 1
        )
        let ids = try await routed.fetchSimilarSongIDs(for: "/songs/remote-0.mp3", limit: 5)
        XCTAssertEqual(ids, ["/songs/remote-0.mp3", "5"])
    }

    // MARK: - 不在资料库里的推荐

    private func entry(_ id: String, _ title: String, by artist: String, extra: String = "") -> String {
        #"{"id":"\#(id)","title":"\#(title)","artist":"\#(artist)","suffix":"mp3","duration":180\#(extra)}"#
    }

    func testServerOnlyQueuesRecommendationsOutsideTheLibraryWithoutStoringThem() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.entries([
            entry("out-1", "Night Ferry", by: "Paper Lanterns"),
            entry("remote-3", "Track 3", by: "Artist 3"),
            entry("out-2", "Track 3 (Remastered 2011)", by: "Artist 3"), // 资料库里那一首的另一份
            entry("out-7", "Track 3 (Live at the Pier)", by: "Artist 3"), // 现场是另一个录音
            entry("out-8", "Track 3 (Kite Remix)", by: "Artist 3"),
            entry("out-9", "Track 3 (Tide Remix)", by: "Artist 3"),
            entry("out-3", "Night Ferry", by: "Paper Lanterns"), // 同一首又来一次
            entry("out-4", "Harbour Film", by: "Paper Lanterns", extra: #","isVideo":true"#),
            #"{"id":"out-5"}"#, // 没有资料
            entry("remote-7", "Track 7", by: "Artist 0"), // 听的人删掉的
            entry("out-6", "Harbour Lights", by: "Paper Lanterns"),
        ], after: 0)])
        fixture.library.deleteSong(fixture.songs[7])
        await fixture.library.waitForPendingIndex()
        let count = fixture.library.songs.count

        let radio = try await ready(ask(fixture))
        XCTAssertEqual(radio.songs.map(\.title), [
            "Track 0", "Night Ferry", "Track 3", "Track 3 (Live at the Pier)", "Track 3 (Kite Remix)", "Track 3 (Tide Remix)",
            "Harbour Lights",
        ])
        XCTAssertEqual(radio.songs[2].id, "local-3", "a song that is in the library stays the library's own")
        XCTAssertTrue(radio.songs.allSatisfy { $0.sourceID == fixture.songs[0].sourceID })
        XCTAssertTrue(radio.songs.dropFirst().allSatisfy { radio.context.origins[$0.id] == .server })

        let player = try makePlayer(fixture)
        player.currentSong = fixture.songs[0]
        player.isLoading = true
        await radio.play(on: player)
        XCTAssertEqual(player.queue.map(\.id), radio.songs.map(\.id))
        await fixture.library.waitForPendingIndex()
        XCTAssertEqual(fixture.library.songs.count, count)
        XCTAssertNil(fixture.library.storedSong(id: radio.songs[1].id))
        player.isLoading = false
    }

    func testOtherRadiosStillKeepToTheLibrary() async throws {
        for mode in [SongRadioSource.serverFirst, .automatic] {
            let fixture = try await makeFixture(mode, replies: [.entries([
                entry("out-1", "Night Ferry", by: "Paper Lanterns"), entry("remote-3", "Track 3", by: "Artist 3"),
            ], after: 0)])
            let radio = try await ready(ask(fixture))
            XCTAssertTrue(radio.songs.contains { $0.id == "local-3" }, "\(mode)")
            XCTAssertTrue(radio.songs.allSatisfy { fixture.library.storedSong(id: $0.id) != nil }, "\(mode)")
        }
    }

    func testServerOnlyContinuesWithSongsOutsideTheLibrary() async throws {
        for (mode, expected) in [
            (SongRadioSource.serverOnly, ["local-2", "Night Ferry", "local-5"]), (.serverFirst, ["local-2", "local-5"]),
        ] {
            let fixture = try await makeFixture(mode, replies: [.entries([
                entry("out-1", "Night Ferry", by: "Paper Lanterns"),
                entry("out-2", "Track 2", by: "Artist 2"), // 队列里已经有资料库的那一首
                entry("remote-5", "Track 5", by: "Artist 5"),
            ], after: 8)])
            let player = try makePlayer(fixture)
            player.currentSong = fixture.songs[1]
            player.isLoading = true
            await player.play(queue: [fixture.songs[1], fixture.songs[2]], songRadio: SongRadioContext(
                source: mode, origins: ["local-2": .server], run: UUID()
            ))
            player.askServerToContinueRadioIfNeeded()
            try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
            try await fixture.clock.waitForSleep(at: 8)
            let waiting = player.installedSongRadio?.serverLink.waiting
            fixture.clock.advance(to: 8)
            await waiting?.value
            let added = player.queue.dropFirst().map { $0.id.hasPrefix("local-") ? $0.id : $0.title }
            XCTAssertEqual(Array(added.prefix(expected.count)), expected, "\(mode)")
            XCTAssertEqual(added.contains("Night Ferry"), mode == .serverOnly, "\(mode)")
            player.isLoading = false
        }
    }

    // MARK: - 没装电台的队列放到头

    /// 播放器读的是这台设备的设置，不是测试自己那一份。
    private func chooseRadioSource(_ source: SongRadioSource) {
        let previous = UserDefaults.standard.string(forKey: SongRadioSource.defaultsKey)
        UserDefaults.standard.set(source.rawValue, forKey: SongRadioSource.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: SongRadioSource.defaultsKey) }
    }

    /// 平常的队列，正在放最后一首。资料库里挑的这就接在后面。
    private func playLastSong(_ index: Int, of fixture: Fixture) async throws -> AudioPlayerService {
        let player = try makePlayer(fixture)
        player.currentSong = fixture.songs[index]
        player.isLoading = true
        player.setQueue([fixture.songs[index]], startAt: 0)
        player.scheduleAutoContinuationIfNeeded()
        await player.autoContinuationTask?.value
        return player
    }

    func testAnOrdinaryQueueContinuesWithTheServersSongsInServerOnly() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.entries([
            entry("out-1", "Night Ferry", by: "Paper Lanterns"),
            entry("out-2", "Track 2", by: "Artist 2"), // 正在放的那一首
            entry("out-3", "Track 2 (Live at the Pier)", by: "Artist 2"),
            entry("remote-5", "Track 5", by: "Artist 5"),
        ], after: 25)])
        chooseRadioSource(.serverOnly)
        let player = try await playLastSong(2, of: fixture)
        XCTAssertNil(player.installedSongRadio)
        XCTAssertNotNil(player.nextSongInQueue(), "Next works while the server is still looking")
        XCTAssertTrue(player.queue.allSatisfy { fixture.library.storedSong(id: $0.id) != nil })

        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        XCTAssertEqual(fixture.server.seeds, ["remote-2"])
        let waiting = try XCTUnwrap(player.serverLink?.waiting)
        try await fixture.clock.waitForSleep(at: 25)
        for moment in stride(from: 4.0, through: 24, by: 4) {
            try await fixture.clock.waitForSleep(at: moment)
            fixture.clock.advance(to: moment)
        }
        fixture.clock.advance(to: 25)
        await waiting.value
        XCTAssertEqual(player.queue.map(\.title), ["Track 2", "Night Ferry", "Track 2 (Live at the Pier)", "Track 5"])
        XCTAssertTrue(player.queueEntries.dropFirst().allSatisfy { player.isAutoContinuationEntry($0) })
        XCTAssertNil(player.installedSongRadio, "an ordinary queue does not turn into a radio")
        XCTAssertNil(fixture.library.storedSong(id: player.queue[1].id))
        XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 1, "one song asks once")
        player.isLoading = false
    }

    func testWhatTheListenerDidMeanwhileIsKept() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.entries([
            entry("out-1", "Night Ferry", by: "Paper Lanterns"),
        ], after: 2)])
        chooseRadioSource(.serverOnly)
        let player = try await playLastSong(2, of: fixture)
        player.appendToQueue([fixture.songs[30]])
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        try await fixture.clock.waitForSleep(at: 2)
        let waiting = player.serverLink?.waiting
        fixture.clock.advance(to: 2)
        await waiting?.value
        XCTAssertEqual(player.queue.map(\.title), ["Track 2", "Track 30", "Night Ferry"])

        // 已经放到别的歌：不换了。
        let other = try await makeFixture(.serverOnly, replies: [.entries([
            entry("out-1", "Night Ferry", by: "Paper Lanterns"),
        ], after: 2)])
        let second = try await playLastSong(2, of: other)
        try await waitUntil { other.server.received("getSimilarSongs2") == 1 }
        try await other.clock.waitForSleep(at: 2)
        advance(second)
        let queue = second.queue.map(\.id)
        let late = second.serverLink?.waiting
        other.clock.advance(to: 2)
        await late?.value
        XCTAssertEqual(second.queue.map(\.id), queue)
        player.isLoading = false
        second.isLoading = false
    }

    func testAnOrdinaryQueueAsksNoServerInOtherModesOrNearItsEnd() async throws {
        for mode in [SongRadioSource.automatic, .serverFirst, .serverOnly] {
            let fixture = try await makeFixture(mode)
            chooseRadioSource(mode)
            let player = try makePlayer(fixture)
            player.currentSong = fixture.songs[2]
            player.isLoading = true
            // 仅服务器：这首只剩五秒，不等它。
            if mode == .serverOnly { player.duration = 180; player.currentTime = 175 }
            player.setQueue([fixture.songs[2]], startAt: 0, keepsCurrentSong: true)
            player.scheduleAutoContinuationIfNeeded()
            await player.autoContinuationTask?.value
            XCTAssertGreaterThan(player.queue.count, 1, "\(mode)")
            XCTAssertTrue(player.queue.allSatisfy { fixture.library.storedSong(id: $0.id) != nil }, "\(mode)")
            XCTAssertNil(player.serverLink, "\(mode)")
            XCTAssertEqual(fixture.server.received("getSimilarSongs2"), 0, "\(mode)")
            player.isLoading = false
        }
    }

    func testASourceTakenOfflineMeanwhileGivesNothingFromOutsideTheLibrary() async throws {
        let fixture = try await makeFixture(.serverOnly, replies: [.entries([
            entry("out-1", "Night Ferry", by: "Paper Lanterns"),
        ], after: 8)])
        let request = await fixture.manager.requestServerSimilarSongs(for: fixture.songs[0], limit: 5)
        let waiting = Task { await request?.answer(in: fixture.library, takesUnindexed: true) }
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        try await fixture.clock.waitForSleep(at: 8)
        fixture.manager.setSourceManuallyOffline(true, sourceID: fixture.songs[0].sourceID)
        fixture.clock.advance(to: 8)
        // 请求跟着断开、还是答复到了才发现已经离线，都一样：没有歌可放。
        if case .songs(let songs)? = await waiting.value { XCTAssertEqual(songs.map(\.title), []) }
    }

    // MARK: - 界面共用的那一份

    func testOneRadioAtATimeAndTheSameButtonCancels() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try makePlayer(fixture)
        let builds = Counter()
        let ended = Counter()
        let toasts = PMToastPresenter()
        let starter = SongRadioStarter(toasts: toasts) { _, _, _ in
            builds.value += 1
            try? await Task.sleep(for: .seconds(3_600))
            ended.value += 1
            return .cancelled
        }
        starter.start(from: fixture.songs[0], in: fixture.library, on: player)
        starter.start(from: fixture.songs[0], in: fixture.library, on: player)
        starter.toggle(from: fixture.songs[0], in: fixture.library, on: player)
        try await waitUntil { builds.value == 1 }
        XCTAssertTrue(starter.isBuilding(from: fixture.songs[0]), "a double tap is one tap")

        // 换一首歌：先前那台不要了。
        starter.start(from: fixture.songs[1], in: fixture.library, on: player)
        try await waitUntil { builds.value == 2 && ended.value == 1 }
        XCTAssertTrue(starter.isBuilding(from: fixture.songs[1]))
        try await waitUntil { toasts.current?.item.showsProgress == true }
        try await Task.sleep(for: .milliseconds(300))
        starter.toggle(from: fixture.songs[1], in: fixture.library, on: player)
        XCTAssertFalse(starter.isBuilding)
        XCTAssertNil(toasts.current)
        try await waitUntil { ended.value == 2 }

        // 提示条上的「取消」是同一回事。
        starter.start(from: fixture.songs[2], in: fixture.library, on: player)
        try await waitUntil { toasts.current?.item.showsProgress == true }
        toasts.current?.item.action?.perform()
        XCTAssertFalse(starter.isBuilding)
        XCTAssertNil(toasts.current)
        try await waitUntil { ended.value == 3 }
    }

    func testASilentServerIsExplainedAndCanBeAskedAgain() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try makePlayer(fixture)
        let builds = Counter()
        let toasts = PMToastPresenter()
        let starter = SongRadioStarter(toasts: toasts) { _, _, onlyServerIsLeft in
            builds.value += 1
            onlyServerIsLeft()
            return builds.value == 1 ? .serverDidNotAnswer : .nothingSimilar
        }
        let reasons = Notes()
        starter.start(from: fixture.songs[0], in: fixture.library, on: player, failed: { reasons.lines.append($0) })
        try await waitUntil { toasts.current != nil }
        let notice = try XCTUnwrap(toasts.current).item
        XCTAssertEqual(notice.message, String(localized: "song_radio_server_no_answer"))
        XCTAssertEqual(notice.action?.title, String(localized: "retry"))
        XCTAssertFalse(starter.isBuilding)
        notice.action?.perform()
        try await waitUntil { toasts.current?.item.message == String(localized: "song_radio_no_matches") }
        XCTAssertEqual(builds.value, 2)
        XCTAssertEqual(reasons.lines, [
            String(localized: "song_radio_server_no_answer"), String(localized: "song_radio_no_matches")
        ], "the page it was started from hears why, both times")
        XCTAssertTrue(player.queue.isEmpty, "nothing was put in the queue")
    }

    func testThePlayerPageSaysItItselfWhileItIsOpen() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try makePlayer(fixture)
        let toasts = PMToastPresenter()
        let starter = SongRadioStarter(toasts: toasts) { _, _, _ in
            try? await Task.sleep(for: .seconds(3_600))
            return .cancelled
        }
        starter.start(from: fixture.songs[0], in: fixture.library, on: player, fromPlayerPage: true)
        XCTAssertEqual(starter.pageNotice?.message, String(localized: "song_radio_building"))
        let page = UUID()
        starter.pageSpot(page, showsNotice: true)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertNil(toasts.current, "the page already says it")
        // 那块地方正说着别的：先不说，也不拿底部的提示条压住播放键。
        starter.pageSpot(page, showsNotice: false)
        XCTAssertNil(toasts.current)
        // 换到全屏效果时两处会同时在一下，先走的那一处不算播放页收起了。
        let fullscreen = UUID()
        starter.pageSpot(fullscreen, showsNotice: true)
        starter.pageSpot(page, showsNotice: nil)
        XCTAssertNil(toasts.current)
        // 收起播放页：底部的提示条接着说，照样能取消。
        starter.pageSpot(fullscreen, showsNotice: nil)
        XCTAssertEqual(toasts.current?.item.showsProgress, true)
        starter.cancel()
        XCTAssertNil(starter.pageNotice)
        XCTAssertNil(toasts.current)
    }

    func testARadioFromAListIsFollowedOnThePlayerPageToo() async throws {
        let fixture = try await makeFixture(.serverOnly)
        let player = try makePlayer(fixture)
        let toasts = PMToastPresenter()
        let release = Counter()
        let starter = SongRadioStarter(toasts: toasts) { _, _, _ in
            while release.value == 0 { try? await Task.sleep(for: .milliseconds(5)) }
            return .nothingSimilar
        }
        starter.start(from: fixture.songs[0], in: fixture.library, on: player)
        try await waitUntil { toasts.current?.item.showsProgress == true }
        // 等的时候打开了播放页：改由它在顶上说，底部那条收掉。
        let page = UUID()
        starter.pageSpot(page, showsNotice: true)
        XCTAssertNil(toasts.current)
        XCTAssertEqual(starter.pageNotice?.showsProgress, true)
        // 结果出来时那块地方正说着播放出错：在底部说几秒，不丢掉。
        starter.pageSpot(page, showsNotice: false)
        release.value = 1
        try await waitUntil { toasts.current != nil }
        XCTAssertEqual(toasts.current?.item.message, String(localized: "song_radio_no_matches"))
        XCTAssertNil(starter.pageNotice)
    }

    func testTheNoticeStaysBelowTheButtonsAtTheTopOfThePlayerPage() {
        func place(_ mode: NowPlayingPlayerLayoutMode, dial: Bool = false, immersive: Bool = false) -> SongRadioNoticePlacement {
            SongRadioNoticePlacement(safeTop: 59, layoutMode: mode, hasCarouselDial: dial, isLyricsImmersive: immersive)
        }
        // 全屏歌词的圆钮从安全区下 8 开始、高 44；横屏骨架的那一排也是。
        let buttons: CGFloat = 59 + 8 + 44
        XCTAssertGreaterThan(place(.portrait, immersive: true).topInset(showsLyrics: true), buttons)
        XCTAssertGreaterThan(place(.compactLandscape).topInset(showsLyrics: false), buttons)
        XCTAssertGreaterThan(place(.wideLandscape).topInset(showsLyrics: true), buttons)
        // 竖屏歌词的顶栏：把手 21，小封面和那几颗键 44。转盘那一行：上沿 4、高 34。
        XCTAssertGreaterThan(place(.portrait).topInset(showsLyrics: true), 59 + 21 + 44)
        XCTAssertGreaterThan(place(.portrait, dial: true).topInset(showsLyrics: false), 59 + 4 + 34)
        XCTAssertEqual(place(.portrait).topInset(showsLyrics: false), 87)

        // 顶上说着播放出错时让开；不在顶上说的版式照画。
        XCTAssertTrue(place(.portrait).showsErrorsOnTop(showsLyrics: true))
        XCTAssertFalse(place(.portrait, immersive: true).showsErrorsOnTop(showsLyrics: true))
        XCTAssertFalse(place(.compactLandscape).showsErrorsOnTop(showsLyrics: false))
    }
}

private actor Tries {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}
