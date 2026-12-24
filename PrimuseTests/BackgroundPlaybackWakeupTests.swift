import AVFoundation
import Observation
import os
@testable import PrimuseKit
import XCTest
@testable import Primuse

/// 锁着屏、放一个小时的歌:时钟每秒走两格,换十几首。看不见的界面、整理曲库的工作各被叫醒几次(MSG-207)。
@MainActor
final class BackgroundPlaybackWakeupTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func setUp() async throws {
        let before = AppBackgroundFlag.state.isSet
        AppBackgroundFlag.state.set(false)
        cleanups.append { AppBackgroundFlag.state.set(before) }
    }

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups = []
    }

    private func eventually(_ message: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("background-wakeups-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "background-wakeups-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makePlayer() throws -> AudioPlayerService {
        AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: try makeDefaults()),
            playbackSessionStore: PlaybackSessionStore(url: makeDirectory().appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
    }

    // MARK: - 播放时钟

    /// 像进度条那样看着播放位置,数被告诉了几次。
    private final class ProgressReader {
        let player: AudioPlayerService
        private let told = OSAllocatedUnfairLock(initialState: 0)
        private var watched = -1

        init(_ player: AudioPlayerService) { self.player = player }

        var timesTold: Int { told.withLock { $0 } }

        /// 告诉一次之后要重新看,同 SwiftUI 重画之后重新登记。
        @MainActor
        func watch() {
            guard watched != timesTold else { return }
            watched = timesTold
            withObservationTracking { _ = player.currentTime } onChange: { [told] in told.withLock { $0 += 1 } }
        }
    }

    private func listen(_ player: AudioPlayerService, _ reader: ProgressReader, ticks: ClosedRange<Int>) {
        for tick in ticks {
            reader.watch()
            player.advanceClock(to: Double(tick) / 2)
        }
        reader.watch()
    }

    func testAnHourBehindALockedScreenRedrawsNoProgressBar() async throws {
        let player = try makePlayer(), reader = ProgressReader(player)
        listen(player, reader, ticks: 1...20)
        XCTAssertEqual(reader.timesTold, 20, "in front every tick shows")

        AppBackgroundFlag.state.set(true)
        listen(player, reader, ticks: 21...7_200)
        XCTAssertEqual(reader.timesTold, 20, "nobody sees it move")
        XCTAssertEqual(player.currentTime, 3_600, "it moves all the same: lock-screen lyrics, reports and resuming read it")
        XCTAssertEqual(player.handoffPlaybackTimeSnapshot(), 3_600)

        // 换歌、在锁屏上拖进度照常告诉。
        player.currentTime = 12
        XCTAssertEqual(reader.timesTold, 21)
        listen(player, reader, ticks: 25...40)
        XCTAssertEqual(reader.timesTold, 21)

        AppBackgroundFlag.state.set(false)
        try await eventually("the page is told once on the way back") { reader.timesTold == 22 }
        reader.watch()
        XCTAssertEqual(player.currentTime, 20)
        listen(player, reader, ticks: 41...45)
        XCTAssertEqual(reader.timesTold, 27, "ticks show again")
    }

    /// 开着画中画歌词时 App 在后台,歌词却看得见:每一格照样告诉。
    func testPictureInPictureLyricsKeepFollowingInTheBackground() throws {
        let player = try makePlayer(), reader = ProgressReader(player)
        AppBackgroundFlag.state.set(true)
        FloatingLyricsService.shared.setPictureInPictureDemand(true)
        listen(player, reader, ticks: 1...10)
        FloatingLyricsService.shared.setPictureInPictureDemand(false)
        XCTAssertEqual(reader.timesTold, 10)
        listen(player, reader, ticks: 11...20)
        XCTAssertEqual(reader.timesTold, 10)
    }

    /// 通知页面的那一下不挪推算用的起点,不然回到前台歌词会往回跳。
    func testReturningDoesNotMoveTheClockItself() throws {
        let player = try makePlayer()
        AppBackgroundFlag.state.set(true)
        player.advanceClock(to: 90)
        let anchor = player.currentTimeAnchor
        player.publishUnseenClock()
        XCTAssertEqual(player.currentTimeAnchor, anchor)
        XCTAssertEqual(player.currentTime, 90)
    }

    /// 位置没变就不再告诉:投屏停着时每秒报来的都是同一个位置。
    func testWritingThePositionItAlreadyHasTellsNobody() throws {
        let player = try makePlayer(), reader = ProgressReader(player)
        for _ in 0..<60 {
            reader.watch()
            player.currentTime = 90
        }
        XCTAssertEqual(reader.timesTold, 1)
        player.currentTime = 91
        XCTAssertEqual(reader.timesTold, 2)

        // 在后台走到 120 时没有告诉;这时拖到 120,数没有变,页面却还不知道。
        AppBackgroundFlag.state.set(true)
        reader.watch()
        player.advanceClock(to: 120)
        XCTAssertEqual(reader.timesTold, 2)
        for _ in 0..<2 {
            player.currentTime = 120
            reader.watch()
        }
        XCTAssertEqual(reader.timesTold, 3)
    }

    // MARK: - 真的在走的时钟

    /// 锁着屏接着放一会儿:进度照走,一次也不告诉页面;回到前台又告诉。
    private func expectASilentClock(_ player: AudioPlayerService, line: UInt = #line) async throws {
        let reader = ProgressReader(player)
        AppBackgroundFlag.state.set(true)
        reader.watch()
        let began = player.currentTime
        try await eventually("it goes on", line: line) { player.currentTime > began + 1.2 }
        XCTAssertEqual(reader.timesTold, 0, line: line)
        AppBackgroundFlag.state.set(false)
        try await eventually("the page follows again", line: line) { reader.timesTold > 0 }
    }

    /// 放歌用的那个定时器,电台不经过引擎也走它。
    func testTheTimerRedrawsNothingBehindALockedScreen() async throws {
        let player = try makePlayer()
        player.playbackKind = .liveRadio
        player.radioPlaybackStartedAt = Date()
        player.isPlaying = true
        player.startTimeUpdater()
        cleanups.append {
            player.stopTimeUpdater()
            player.isPlaying = false
        }
        try await expectASilentClock(player)
    }

    /// 能真的放出声音(静音)的播放器,不留收听记录。
    private func makeAudiblePlayer(_ sources: SourceManager) throws -> AudioPlayerService {
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.prewarmQueueCount = 0
        let player = AudioPlayerService(
            sourceManager: sources, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: makeDirectory().appendingPathComponent("session.json"))
        )
        player.audioEngine.setVolume(0, persist: false)
        let history = PlayHistoryStore.shared.isRecordingSuspended, scrobbling = ScrobbleService.shared.isSuspended
        let modes = ListeningPlayModeStore.shared.ledger
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        cleanups.append {
            player.stop()
            ListeningPlayModeStore.shared.update { $0 = modes }
            PlayHistoryStore.shared.isRecordingSuspended = history
            ScrobbleService.shared.isSuspended = scrobbling
        }
        return player
    }

    func testARealSongRedrawsNothingBehindALockedScreen() async throws {
        let directory = makeDirectory()
        let file = try OfflineAudioFixture.writeWAV(
            to: directory.appendingPathComponent("tone.wav"), seconds: 30, sampleRate: 22_050, channels: 1
        )
        let source = MusicSource(id: "tone-\(UUID().uuidString)", name: "Tones", type: .local)
        let sources = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            LocalFileSource(sourceID: source.id, basePath: directory)
        })
        let player = try makeAudiblePlayer(sources)
        let song = Song(
            id: source.id, title: "Tone", duration: 30, fileFormat: .wav, filePath: file.lastPathComponent, sourceID: source.id
        )
        player.setQueue([song])
        await player.play(song: song)
        for _ in 0..<1_000 where !player.audioEngine.isActuallyPlaying || player.currentTime < 0.6 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(player.audioEngine.isActuallyPlaying && player.currentTime >= 0.6, "This host cannot start an audio engine")
        try await expectASilentClock(player)
    }

    /// 放着画面时走的是 AVPlayer 的周期回调,不是定时器。
    func testAVideoRedrawsNothingBehindALockedScreen() async throws {
        let directory = makeDirectory()
        try await writeSilentVideo(to: directory.appendingPathComponent("episode.mp4"))
        let source = MusicSource(name: "Episodes", type: .local, basePath: directory.path)
        let sources = SourceManager(sourcesProvider: { [source] })
        let player = try makeAudiblePlayer(sources)
        let episode = Song(
            id: UUID().uuidString, title: "Episode", duration: 30, fileFormat: .mp4, filePath: "/episode.mp4",
            sourceID: source.id, genre: "Podcast", mvPath: "/episode.mp4"
        )
        let showsVideo = UserDefaults.standard.object(forKey: SpokenWordVideoPolicy.preferenceKey) as? Bool
        cleanups.append {
            player.stop()
            SpokenWordStore.shared.clearPosition(forSongID: episode.id)
            sources.cancelMusicVideoDownloads(keeping: nil)
            sources.deleteSourceCaches(sourceID: source.id)
            UserDefaults.standard.set(showsVideo, forKey: SpokenWordVideoPolicy.preferenceKey)
        }
        player.setShowsSpokenWordVideo(false)
        player.currentSong = episode
        player.currentTime = 5
        player.isPlaying = true
        player.setShowsSpokenWordVideo(true)
        for _ in 0..<1_000 where player.musicVideoPlayer?.timeControlStatus != .playing || player.currentTime < 6 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(player.musicVideoPlayer?.timeControlStatus == .playing && player.currentTime >= 6, "This host cannot play a video")
        try await expectASilentClock(player)
    }

    /// 30 秒、只有两帧黑画面的视频。
    private func writeSilentVideo(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 32, AVVideoHeightKey: 32,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var created: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32ARGB, nil, &created)
        let frame = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        for second in [0.0, 29] {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(seconds: second, preferredTimescale: 600)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 30, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// 投到音箱上:每秒问一次放到哪了。锁着屏时走的那一格不告诉;音箱停着时问来的一直是同一个位置,在前台也只告诉一次。
    func testAPausedSpeakerIsAskedEverySecondButRedrawsOnce() async throws {
        let reply = "<RelTime>0:01:30</RelTime><TrackDuration>0:04:00</TrackDuration>"
            + "<CurrentTransportState>PAUSED_PLAYBACK</CurrentTransportState>"
        let speaker = try LocalCloudServer(response: .init(status: 200, body: Data(reply.utf8)))
        let address = try await speaker.start()
        let player = try makePlayer(), reader = ProgressReader(player)
        let renderer = RemoteRenderer(
            udn: "speaker", friendlyName: "Speaker", host: "127.0.0.1", location: address,
            avTransportControlURL: address, lastSeen: Date()
        )
        player.castingRenderer = renderer
        player.castingController = RemoteRendererController(renderer: renderer)
        cleanups.append {
            player.castingPositionTask?.cancel()
            player.castingController = nil
            player.castingRenderer = nil
            speaker.stop()
        }
        AppBackgroundFlag.state.set(true)
        reader.watch()
        player.startCastingPolling()
        try await eventually("the speaker answered") { player.currentTime == 90 }
        XCTAssertEqual(reader.timesTold, 0)

        AppBackgroundFlag.state.set(false)
        try await eventually("told on the way back") { reader.timesTold == 1 }
        let asked = speaker.requestCount
        try await eventually("asked twice more, two requests each") {
            reader.watch()
            return speaker.requestCount >= asked + 5
        }
        XCTAssertEqual(player.currentTime, 90)
        XCTAssertEqual(reader.timesTold, 1)
    }

    // MARK: - 放着的时候隔一会儿记一次的进度

    /// 时钟从第 `start` 分钟走 `minutes` 分钟,每走一格做一次 `tick`,参数是放到第几秒。
    private func playOn(
        _ player: AudioPlayerService, fromMinute start: Int, minutes: Int, tick: (TimeInterval) async -> Void
    ) async {
        for step in (start * 120 + 1)...((start + minutes) * 120) {
            let position = Double(step) / 2
            player.advanceClock(to: position)
            await tick(position)
        }
    }

    /// 从歌单点的歌放到哪了:在前台每 15 秒记一次,锁着屏一分钟一次,停下当场记。
    func testThePlaylistPositionIsSavedOnceAMinuteBehindALockedScreen() async throws {
        let playlist = "playlist-\(UUID().uuidString)", player = try makePlayer()
        let song = Song(
            id: "song-\(UUID().uuidString)", title: "Quiet Evening", duration: 900, fileFormat: .flac,
            filePath: "/quiet-evening.flac", sourceID: "shelf"
        )
        let began = Date(timeIntervalSince1970: 2_000_000)
        let recorder = PlaylistResumeRecorder.shared, ledger = PlaylistResumeLedger.shared
        cleanups.append {
            player.isPlaying = false
            recorder.begin(playlistID: nil)
            ledger.remove(playlistID: playlist)
            PlaylistResumeTracking.reportedSongID = nil
            PlaylistResumeTracking.reportedSongIsEligible = false
        }
        player.currentSong = song
        player.duration = 900
        player.isPlaying = true
        recorder.begin(playlistID: playlist)
        recorder.songChanged(to: song.id, isMember: true, duration: 900, now: began)
        PlaylistResumeTracking.restoredActivePlaylist = true
        PlaylistResumeTracking.awaitingInstall = false
        PlaylistResumeTracking.reportedSongID = song.id
        PlaylistResumeTracking.reportedSongIsEligible = true

        var saves = 0, saved = ledger.point(for: playlist)?.updatedAt
        func tick(at position: TimeInterval) {
            player.playlistResumeTick(now: began.addingTimeInterval(position))
            guard let latest = ledger.point(for: playlist)?.updatedAt, latest != saved else { return }
            saves += 1
            saved = latest
        }
        await playOn(player, fromMinute: 0, minutes: 5) { tick(at: $0) }
        XCTAssertEqual(saves, 20)

        AppBackgroundFlag.state.set(true)
        saves = 0
        await playOn(player, fromMinute: 5, minutes: 5) { tick(at: $0) }
        XCTAssertEqual(saves, 5)
        XCTAssertEqual(ledger.point(for: playlist)?.position, 600)

        player.advanceClock(to: 612)
        player.isPlaying = false
        XCTAssertEqual(ledger.point(for: playlist)?.position, 612, "stopping saves at once")
    }

    /// 只记下送来几次、最后送到哪的 Songloft。
    private actor PlaylistProgressServer: SongloftProgressAccess {
        private(set) var writes = 0
        private(set) var position: Int64 = 0
        private var version: Int64 = 0

        func playlistProgress(id: Int64) async throws -> SongloftProgress { progress(of: nil) }

        func setPlaylistProgress(id: Int64, update: SongloftProgressWrite) async throws -> SongloftProgress {
            writes += 1
            position = update.positionMs
            version += 1
            return progress(of: update.songID)
        }

        func clearPlaylistProgress(id: Int64) async throws {}

        private func progress(of song: Int64?) -> SongloftProgress {
            SongloftProgress(
                song: song.map { .init(id: $0) }, positionMs: position, playMode: "", completed: false, invalid: false,
                version: version, updatedAt: nil
            )
        }
    }

    /// 从 Songloft 歌单点的歌:在前台每 5 秒告诉服务器一次放到哪,锁着屏 30 秒一次,停下当场告诉。
    func testTheServerHearsThePlaylistPositionTwiceAMinuteBehindALockedScreen() async throws {
        let server = PlaylistProgressServer(), player = try makePlayer()
        let source = "songloft-\(UUID().uuidString)", session = player.songloftSession
        _ = await session.open(session.reset(), access: server, source: source, playlist: 7, scope: "test")
        cleanups.append {
            player.isPlaying = false
            session.reset()
        }
        player.currentSong = Song(
            id: "song-\(UUID().uuidString)", title: "Quiet Evening", duration: 900, fileFormat: .mp3,
            filePath: SongloftAPIProtocol.trackPath(id: 4, fileExtension: "mp3"), sourceID: source
        )
        player.duration = 900
        player.isPlaying = true
        XCTAssertTrue(session.active)

        func tick(at position: TimeInterval) async {
            player.songloftTick()
            await session.drain()
        }
        await playOn(player, fromMinute: 0, minutes: 5) { await tick(at: $0) }
        let inFront = await server.writes
        XCTAssertEqual(inFront, 60)

        AppBackgroundFlag.state.set(true)
        await playOn(player, fromMinute: 5, minutes: 5) { await tick(at: $0) }
        let behindTheLockedScreen = await server.writes - inFront
        XCTAssertEqual(behindTheLockedScreen, 10)

        player.advanceClock(to: 612)
        player.isPlaying = false
        await session.drain()
        let last = await server.position
        XCTAssertEqual(last, 612_000, "stopping tells the server at once")
    }

    /// 听书停下来(暂停、来电话、换章)时在后台:攒着的进度当场推给 iCloud,App 随时会被挂起。在前台照旧攒着。
    func testStoppingBehindALockedScreenSendsTheListeningProgressAtOnce() async throws {
        let push = SpokenWordStore.shared.cloudPush, player = try makePlayer()
        await push.finish()
        push.schedule(.relaxed)
        player.isPlaying = true
        player.isPlaying = false
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(push.pending, .relaxed)

        AppBackgroundFlag.state.set(true)
        player.isPlaying = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(push.pending, .relaxed)
        player.isPlaying = false
        try await eventually("sent") { push.pending == nil }
        await push.finish()
    }

    // MARK: - 换歌不是停下

    @MainActor
    private final class Reports {
        var changes: [Bool] = []
        /// 要了还没还的后台时间。
        var held = 0
        var expire: [@MainActor @Sendable () -> Void] = []

        var system: BackgroundTimeAssertion.System {
            BackgroundTimeAssertion.System { [self] _, expired in
                expire.append(expired)
                held += 1
                return expire.count
            } end: { [self] _ in
                held -= 1
            }
        }
    }

    private func change(
        _ settling: PlaybackActivitySettling, _ reports: Reports, _ steps: [PlaybackActivitySettling.Activity]
    ) {
        for (previous, activity) in zip(steps, steps.dropFirst()) {
            settling.activityChanged(from: previous, to: activity) { reports.changes.append($0) }
        }
    }

    /// 换了十八首,「停了」一次也没报。每放起一首都报一次「在放」:那一刻的安排是不是「放着歌」的那一套,由听的那边对
    /// (`BackgroundPlaybackArrangementTests`)。
    func testAnHourOfSongChangesInTheBackgroundNeverReportsAStop() async throws {
        let reports = Reports()
        let settling = PlaybackActivitySettling(
            background: AppBackgroundState(isSet: true), grace: .milliseconds(300), system: reports.system
        )
        for song in 0..<18 {
            change(settling, reports, song.isMultiple(of: 2)
                ? [.playing, .stopped, .playing]
                : [.playing, .loading, .stopped, .loading, .playing])
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(reports.changes, Array(repeating: true, count: 18))
        XCTAssertEqual(reports.held, 0)
    }

    func testAPauseInTheBackgroundIsReportedOnceItLasts() async throws {
        let reports = Reports()
        let settling = PlaybackActivitySettling(
            background: AppBackgroundState(isSet: true), grace: .milliseconds(100), system: reports.system
        )
        change(settling, reports, [.playing, .stopped])
        XCTAssertEqual(reports.changes, [])
        XCTAssertEqual(reports.held, 1, "the system could suspend the app before the report")
        try await eventually("reported") { reports.changes == [false] }
        XCTAssertEqual(reports.held, 0)
        change(settling, reports, [.stopped, .loading, .playing])
        XCTAssertEqual(reports.changes, [false, true])
    }

    /// 慢网上下一首要读很久:读着的时候不算停,系统不再给时间了才算。
    func testASlowNextSongIsNotAStopUntilTheSystemTakesTheTimeBack() async throws {
        let reports = Reports()
        let settling = PlaybackActivitySettling(
            background: AppBackgroundState(isSet: true), grace: .milliseconds(50), system: reports.system
        )
        change(settling, reports, [.playing, .loading])
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(reports.changes, [])
        reports.expire[0]()
        XCTAssertEqual(reports.changes, [false], "checkpoints are saved before the app is suspended")
        XCTAssertEqual(reports.held, 0)
        change(settling, reports, [.loading, .playing])
        XCTAssertEqual(reports.changes, [false, true])
    }

    func testInFrontEveryChangeIsReportedAtOnce() {
        let reports = Reports()
        let settling = PlaybackActivitySettling(
            background: AppBackgroundState(), grace: .seconds(60), system: reports.system
        )
        change(settling, reports, [.stopped, .loading, .playing, .stopped, .playing, .loading, .stopped])
        XCTAssertEqual(reports.changes, [true, false, true, false])
        XCTAssertEqual(reports.held, 0)
    }

    /// 停下还没报就回到了前台:场景那边自己重新安排过了,晚到的「停了」会把前台的做法又换成后台的。
    func testAStopThatWasStillWaitingIsDroppedWhenTheAppReturns() async throws {
        let reports = Reports(), background = AppBackgroundState(isSet: true)
        let settling = PlaybackActivitySettling(background: background, grace: .milliseconds(50), system: reports.system)
        change(settling, reports, [.playing, .stopped])
        background.set(false)
        try await eventually("the held time goes back") { reports.held == 0 }
        XCTAssertEqual(reports.changes, [])
        change(settling, reports, [.stopped, .playing])
        XCTAssertEqual(reports.changes, [true])
    }

    // MARK: - 看不见的页面与整理工作

    /// 放着歌时曲库变二十次,「保持离线」一次也不重算;回到前台算一趟。
    func testAlwaysDownloadPlansOnceWhenTheAppReturns() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let coordinator = AlwaysDownloadCoordinator(
            library: library, sourcesStore: SourcesStore(storageDirectoryURL: makeDirectory()),
            sourceManager: SourceManager(sourcesProvider: { [] }), player: try makePlayer(), defaults: try makeDefaults()
        )
        await library.whenUsable()
        AppBackgroundFlag.state.set(true)
        coordinator.start()
        for _ in 0..<20 {
            coordinator.sourceScanDidComplete()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(coordinator.pinRevision, 0)

        AppBackgroundFlag.state.set(false)
        coordinator.setApplicationActive(true)
        try await eventually("planned after the return") { coordinator.pinRevision == 1 }
        coordinator.setApplicationActive(false)
    }

    func testRepeatedLooksSlowDownInTheBackground() {
        XCTAssertEqual(AppBackgroundFlag.pollInterval, .milliseconds(250))
        AppBackgroundFlag.state.set(true)
        XCTAssertEqual(AppBackgroundFlag.pollInterval, .seconds(2))
    }

    /// 清理旧封面、旧歌曲文件的那几趟:在后台等回到前台那一下,不隔一秒问一次。
    func testCacheCleanupIsNotAskedEverySecondWhileTheAppIsAway() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        AppBackgroundFlag.state.set(true)
        let cleanup = Task {
            var pacer = CacheCleanupPacer()
            pacer.isPaused = {
                asked.withLock { $0 += 1 }
                return AppBackgroundFlag.state.isSet
            }
            try await pacer.checkpoint()
        }
        try await Task.sleep(for: .milliseconds(2_300))
        XCTAssertEqual(asked.withLock { $0 }, 1)
        AppBackgroundFlag.state.set(false)
        try await cleanup.value
        XCTAssertLessThanOrEqual(asked.withLock { $0 }, 3)
    }
}
