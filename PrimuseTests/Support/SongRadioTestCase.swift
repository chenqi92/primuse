import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 歌曲电台遇上一台答得慢的 Navidrome：假服务器、测试自己拨的钟、一份小曲库和不出声的播放器。
/// 服务器的答复和 App 的等待都照同一只钟走（`SlowServerClock`），不真等。
@MainActor
class SongRadioTestCase: XCTestCase {
    @MainActor
    final class Counter {
        var value = 0
    }

    @MainActor
    final class Notes {
        var lines: [String] = []
    }

    struct Fixture {
        let server: SlowNavidrome
        let clock: SlowServerClock
        let manager: SourceManager
        let library: MusicLibrary
        let defaults: UserDefaults
        let directory: URL
        let songs: [Song]
    }

    func song(id: String, index: Int, sourceID: String) -> Song {
        Song(
            id: id, title: "Track \(index)", albumID: "album-\(index % 9)", albumTitle: "Album \(index % 9)",
            artistName: "Artist \(index % 7)", trackNumber: index, duration: 180, fileFormat: .mp3,
            filePath: "/songs/remote-\(index).mp3", sourceID: sourceID, genre: "Jazz", year: 2001
        )
    }

    func makeFixture(
        _ mode: SongRadioSource, serverType: String = "navidrome", replies: [SlowNavidrome.Reply] = []
    ) async throws -> Fixture {
        let host = "slow-\(UUID().uuidString.lowercased()).invalid"
        let clock = SlowServerClock()
        let server = SlowNavidrome(type: serverType, clock: clock, replies: replies)
        SlowNavidromeProtocol.register(server, host: host)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: host))
        defaults.set(mode.rawValue, forKey: SongRadioSource.defaultsKey)
        defaults.set(false, forKey: SongRadioSource.lastFmEnabledKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(host)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowNavidromeProtocol.self]
        let session = URLSession(configuration: configuration)
        // 最先登记的最后做：曲库关好以后才删目录。
        addTeardownBlock {
            session.invalidateAndCancel()
            SlowNavidromeProtocol.unregister(host: host)
            UserDefaults(suiteName: host)?.removePersistentDomain(forName: host)
            try? FileManager.default.removeItem(at: directory)
        }
        let connector = SubsonicSource(
            sourceID: host, sourceType: .navidrome, host: host, port: nil, useSsl: true,
            basePath: nil, username: "fixture", password: "fixture", session: session
        )
        let source = MusicSource(id: host, name: "Fixture", type: .navidrome, host: host, port: 4533)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        manager.similarSongRequests = ServerSimilarSongsRequest.board(
            now: { clock.now }, sleep: { try await clock.sleep($0) }
        )
        let library = closingAtTeardown(MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic
        ))
        let songs = (0..<40).map { song(id: "local-\($0)", index: $0, sourceID: host) }
        library.addSongs(songs, affectedSourceIDs: [host])
        await library.waitForPendingIndex()
        return Fixture(
            server: server, clock: clock, manager: manager, library: library, defaults: defaults,
            directory: directory, songs: songs
        )
    }

    func makePlayer(_ fixture: Fixture) throws -> AudioPlayerService {
        let memory = MusicSessionMemoryStore(
            defaults: fixture.defaults, url: fixture.directory.appendingPathComponent("music-memory.json")
        )
        addTeardownBlock { @MainActor in await memory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            sourceManager: fixture.manager, library: fixture.library,
            playbackSettings: PlaybackSettingsStore(defaults: fixture.defaults),
            playbackSessionStore: PlaybackSessionStore(url: fixture.directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: memory,
            queueBookmarkStore: QueueBookmarkStore(directory: fixture.directory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("Queue tests must not start audio") }
        )
        player.playbackSettings.autoContinueSimilarEnabled = true
        player.shuffleEnabled = false
        player.repeatMode = .off
        return player
    }

    func ask(
        _ fixture: Fixture, waits: SongRadioWaits = .listener, explained: Counter? = nil
    ) -> Task<SongRadioAnswer, Never> {
        Task { @MainActor in
            await SongRadioBuilder.answer(
                from: fixture.songs[0], in: fixture.library, manager: fixture.manager, defaults: fixture.defaults,
                waits: waits, whileOnlyServerIsLeft: { explained?.value += 1 }
            )
        }
    }

    /// 界面上点「歌曲电台」走的那一份，问的是这台假服务器。
    func makeStarter(_ fixture: Fixture) -> SongRadioStarter {
        SongRadioStarter(toasts: PMToastPresenter()) { seed, library, onlyServerIsLeft in
            await SongRadioBuilder.answer(
                from: seed, in: library, manager: fixture.manager, defaults: fixture.defaults,
                whileOnlyServerIsLeft: onlyServerIsLeft
            )
        }
    }

    func ready(
        _ answer: Task<SongRadioAnswer, Never>, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> SongRadioQueue {
        let result = await answer.value
        guard case .ready(let radio) = result else {
            XCTFail("Expected a radio, got \(result)", file: file, line: line)
            throw CancellationError()
        }
        return radio
    }

    /// 先等的那 4 秒过去了，服务器还没有答复；`due` 是它打算答复的时刻。
    /// 请求和各处的时限都在 0 秒那一刻开始算了才拨钟，不然后开始的那个会晚 4 秒。
    func passStandInWait(_ fixture: Fixture, answerDue due: TimeInterval? = nil) async throws {
        try await waitUntil { fixture.server.received("getSimilarSongs2") == 1 }
        for deadline in [4, SlowAnswerPolicy.similarSongs.answerLimit, due].compactMap({ $0 }) {
            try await fixture.clock.waitForSleep(at: deadline)
        }
        fixture.clock.advance(to: 4)
    }

    /// 第 `attempt` 次已经问到服务器那里，到 `moment` 时 App 断开它。
    func cutOffAttempt(_ attempt: Int, at moment: TimeInterval, _ fixture: Fixture) async throws {
        try await waitUntil { fixture.server.received("getSimilarSongs2") == attempt }
        try await fixture.clock.waitForSleep(at: moment)
        fixture.clock.advance(to: moment)
    }

    /// 服务器 4 秒没答复，电台先用曲库里的开始。起始歌曲当作正在起播，装队列时不出声。
    func startWithStandIns(
        _ fixture: Fixture, explained: Counter? = nil
    ) async throws -> (AudioPlayerService, SongRadioQueue) {
        let answer = ask(fixture, explained: explained)
        try await passStandInWait(fixture, answerDue: 25)
        let radio = try await ready(answer)
        XCTAssertNotNil(radio.late)
        let player = try makePlayer(fixture)
        player.currentSong = fixture.songs[0]
        player.isLoading = true
        await radio.play(on: player)
        return (player, radio)
    }

    /// 装上一台服务器的推荐都已经到了的电台，第一首是起始歌曲。
    func startRadio(_ source: SongRadioSource, with songs: [Song], on player: AudioPlayerService) async {
        player.currentSong = songs[0]
        player.isLoading = true
        await player.play(queue: songs, songRadio: SongRadioContext(
            source: source,
            origins: Dictionary(uniqueKeysWithValues: songs.dropFirst().map { ($0.id, SongRadioOrigin.server) }),
            run: UUID()
        ))
    }

    /// 服务器这时才答复，等播放器把它换进队列。
    func answerLate(_ fixture: Fixture, _ player: AudioPlayerService, at moment: TimeInterval = 25) async {
        do { try await fixture.clock.waitForSleep(at: moment) } catch { XCTFail("The server was never asked") }
        let waiting = player.installedSongRadio?.serverLink.waiting
        XCTAssertNotNil(waiting)
        fixture.clock.advance(to: moment)
        await waiting?.value
    }

    /// 往后走 `steps` 首，像自然播完一样。
    func advance(_ player: AudioPlayerService, steps: Int = 1) {
        for _ in 0..<steps { XCTAssertTrue(player.advanceToNextIndex()) }
        player.currentSong = player.queuedSong(at: player.currentIndex)
    }

    /// 队列页上那一行的垃圾桶。
    func remove(_ entry: QueueEntry, from player: AudioPlayerService) {
        let row = QueueReorderOccurrenceID(queueEntryID: entry.id, roundOffset: 0)
        XCTAssertTrue(player.removeUpcomingQueueEntry(row))
    }

    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<5_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
}

/// 只有测试拨钟：App 的时限和假服务器的答复都照同一只钟走。
final class SlowServerClock: @unchecked Sendable {
    private struct Sleeper {
        let deadline: TimeInterval
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var instant: TimeInterval = 0
    private var sleepers: [UUID: Sleeper] = [:]

    var now: TimeInterval { lock.withLock { instant } }

    func advance(to value: TimeInterval) {
        let due = lock.withLock { () -> [Sleeper] in
            instant = value
            let due = sleepers.filter { $0.value.deadline <= value }
            for id in due.keys { sleepers.removeValue(forKey: id) }
            return Array(due.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    func sleep(_ interval: TimeInterval) async throws {
        guard interval > 0 else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        sleepers[id] = Sleeper(deadline: instant + interval, continuation: continuation)
                    }
                }
            }
        } onCancel: {
            let sleeper = self.lock.withLock { self.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func waitForSleep(at deadline: TimeInterval, count: Int = 1) async throws {
        for _ in 0..<5_000 {
            let found = lock.withLock { sleepers.values.filter { abs($0.deadline - deadline) < 0.000_01 }.count }
            if found >= count { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
}

/// 一台答得慢的服务器：每次找相似歌曲按 `replies` 的顺序答复，多久答复由测试的钟决定。
final class SlowNavidrome: @unchecked Sendable {
    enum Reply: Sendable {
        case songs([Int], after: TimeInterval)
        /// 带着歌名、艺人这些资料的条目，照写的 JSON 给。
        case entries([String], after: TimeInterval)
        case status(Int)
        /// 状态码是 200，正文里说不行。
        case refusal
        /// 一直不答复，等到对面断开。
        case silence
    }

    let type: String
    let clock: SlowServerClock
    private let lock = NSLock()
    private var replies: [Reply]
    private var counts: [String: Int] = [:]
    private var askedSeeds: [String] = []
    private var cuts = 0

    init(type: String, clock: SlowServerClock, replies: [Reply]) {
        self.type = type
        self.clock = clock
        self.replies = replies
    }

    /// 对面没等到答复就断开的次数。
    var cutOff: Int { lock.withLock { cuts } }
    var seeds: [String] { lock.withLock { askedSeeds } }
    func received(_ method: String) -> Int { lock.withLock { counts[method] ?? 0 } }
    func noteCutOff() { lock.withLock { cuts += 1 } }

    func nextReply(to method: String, seed: String) -> Reply {
        lock.withLock {
            counts[method, default: 0] += 1
            askedSeeds.append(seed)
            return replies.isEmpty ? .silence : replies.removeFirst()
        }
    }
}

final class SlowNavidromeProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: SlowNavidrome] = [:]

    private let state = NSLock()
    private var isWaiting = false
    private var server: SlowNavidrome?
    private var work: Task<Void, Never>?

    static func register(_ server: SlowNavidrome, host: String) { lock.withLock { servers[host] = server } }
    static func unregister(host: String) { _ = lock.withLock { servers.removeValue(forKey: host) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.lock.withLock({ Self.servers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        self.server = server
        let method = url.lastPathComponent.replacingOccurrences(of: ".view", with: "")
        switch method {
        case "ping":
            finish(#"{"status":"ok","type":"\#(server.type)","openSubsonic":true}"#)
        case "getSimilarSongs2", "getSimilarSongs":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let seed = query.first(where: { $0.name == "id" })?.value ?? ""
            switch server.nextReply(to: method, seed: seed) {
            case .status(let status):
                finish("{}", status: status)
            case .refusal:
                finish(#"{"status":"failed","error":{"code":70,"message":"No such method"}}"#)
            case .songs(let songs, let delay):
                let list = songs.map { #"{"id":"remote-\#($0)"}"# }.joined(separator: ",")
                let key = method == "getSimilarSongs2" ? "similarSongs2" : "similarSongs"
                answer(after: delay, by: server.clock, with: #"{"status":"ok","\#(key)":{"song":[\#(list)]}}"#)
            case .entries(let entries, let delay):
                let key = method == "getSimilarSongs2" ? "similarSongs2" : "similarSongs"
                answer(after: delay, by: server.clock, with: #"{"status":"ok","\#(key)":{"song":[\#(entries.joined(separator: ","))]}}"#)
            case .silence:
                state.withLock { isWaiting = true }
            }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {
        work?.cancel()
        if stopsWaiting() { server?.noteCutOff() }
    }

    private func answer(after delay: TimeInterval, by clock: SlowServerClock, with body: String) {
        guard delay > 0 else { return finish(body) }
        state.withLock { isWaiting = true }
        // `URLProtocol` 不算 Sendable；这里的状态都在 `state` 锁里改。
        nonisolated(unsafe) let request = self
        work = Task {
            do { try await clock.sleep(delay) } catch { return }
            if request.stopsWaiting() { request.finish(body) }
        }
    }

    /// 还在等就不等了：答复和断开只有先到的那一个算数。
    private func stopsWaiting() -> Bool {
        state.withLock {
            defer { isWaiting = false }
            return isWaiting
        }
    }

    private func finish(_ body: String, status: Int = 200) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"subsonic-response":\#(body)}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

actor SimilarSongsStubConnector: ServerSimilarSongsConnector {
    let sourceID: String

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func fetchSimilarSongIDs(for path: String, limit: Int) async throws -> [String] { [path, String(limit)] }
}
