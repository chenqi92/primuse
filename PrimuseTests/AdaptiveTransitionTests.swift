@preconcurrency import AVFoundation
import PrimuseKit
import XCTest
@testable import Primuse

/// Smart crossfade that keeps albums as mastered and adapts the blend to how
/// one song ends and the next opens: the probes on generated files, the
/// decision cache, and real transitions on generated files in the simulator.
@MainActor
final class AdaptiveTransitionTests: XCTestCase {
    private static let sampleRate = 44_100.0

    // MARK: - Generated audio

    /// A file whose level over time is `amplitude(second)`; 440 Hz sine.
    private func writeFile(
        _ name: String,
        in directory: URL,
        seconds: Double,
        container: String = "wav",
        channels: AVAudioChannelCount = 1,
        sampleRate: Double = AdaptiveTransitionTests.sampleRate,
        amplitude: (Double) -> Double
    ) throws -> URL {
        let url = directory.appendingPathComponent(name).appendingPathExtension(container)
        var settings: [String: Any] = [
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        switch container {
        case "flac": settings[AVFormatIDKey] = kAudioFormatFLAC
        case "m4a":
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateKey] = 128_000
        default:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = file.processingFormat
        let chunk = Int(sampleRate)
        var written = 0
        let total = Int(seconds * sampleRate)
        while written < total {
            let count = min(chunk, total - written)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let data = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<count {
                let time = Double(written + frame) / sampleRate
                let sample = Float(amplitude(time) * sin(2 * Double.pi * 440 * time))
                for channel in 0..<Int(channels) { data[channel][frame] = sample }
            }
            try file.write(from: buffer)
            written += count
        }
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdaptiveTransition-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func db(_ decibels: Double) -> Double { pow(10, decibels / 20) }

    /// `body` seconds at -12 dBFS, then `ending(secondsSinceBody)` (nil = silence) up to `total`.
    private func tailFile(
        _ name: String,
        in directory: URL,
        body: Double,
        total: Double,
        container: String = "wav",
        channels: AVAudioChannelCount = 1,
        sampleRate: Double = AdaptiveTransitionTests.sampleRate,
        ending: @escaping (Double) -> Double?
    ) throws -> URL {
        try writeFile(name, in: directory, seconds: total, container: container, channels: channels,
                      sampleRate: sampleRate) { time in
            time < body ? self.db(-12) : (ending(time - body).map { self.db($0) } ?? 0)
        }
    }

    private func factory(for url: URL) -> TransitionEnvelopeProbe.StreamFactory {
        let decoder = NativeAudioDecoder()
        let format = TransitionEnvelopeProbe.requestedFormat!
        return { start in
            decoder.decode(from: url, outputFormat: format, startingAt: start, onResolveSourceLength: nil)
        }
    }

    // MARK: - Probes on generated files

    func testTailProbeSeesAFadeOutAColdEndAndAnOrdinaryEnding() async throws {
        let directory = try temporaryDirectory()
        let fade = try tailFile("fade", in: directory, body: 24, total: 31) { u in u < 6 ? -12 - 48 * u / 6 : nil }
        let cold = try tailFile("cold", in: directory, body: 30, total: 31) { _ in nil }
        let ordinary = try tailFile("ordinary", in: directory, body: 29, total: 31) { u in
            u < 2 ? -12 - 8.686 * u / 0.2 : nil
        }

        let fadedRaw = await TransitionEnvelopeProbe.measureTail(duration: 31, timeLimit: 30, makeStream: factory(for: fade))
        let faded = try XCTUnwrap(fadedRaw)
        guard case .fadeOut = faded.character.kind else { return XCTFail("fade: \(faded.character.kind)") }
        XCTAssertEqual(faded.decodedEnd, 31, accuracy: 0.1)
        XCTAssertGreaterThan(faded.character.trailingSilence, 1)

        let stoppedRaw = await TransitionEnvelopeProbe.measureTail(duration: 31, timeLimit: 30, makeStream: factory(for: cold))
        let stopped = try XCTUnwrap(stoppedRaw)
        XCTAssertEqual(stopped.character.kind, .coldEnd)
        XCTAssertEqual(stopped.character.trailingSilence, 1, accuracy: 0.1)

        let plainRaw = await TransitionEnvelopeProbe.measureTail(duration: 31, timeLimit: 30, makeStream: factory(for: ordinary))
        let plain = try XCTUnwrap(plainRaw)
        XCTAssertEqual(plain.character.kind, .ordinary)
    }

    func testHeadProbeSeesAnImmediateOnsetAndAQuietIntro() async throws {
        let directory = try temporaryDirectory()
        let immediate = try writeFile("immediate", in: directory, seconds: 12) { time in
            time < 1 ? 0 : self.db(-12)
        }
        let quiet = try writeFile("quiet", in: directory, seconds: 14) { time in
            time < 6 ? self.db(-36) : self.db(-12)
        }
        let rising = try writeFile("rising", in: directory, seconds: 14) { time in
            self.db(-12 - 20 * (1 - min(time / 3, 1)))
        }
        let hitRaw = await TransitionEnvelopeProbe.measureHead(timeLimit: 30, makeStream: factory(for: immediate))
        let hit = try XCTUnwrap(hitRaw)
        XCTAssertEqual(hit.kind, .immediate)
        let introRaw = await TransitionEnvelopeProbe.measureHead(timeLimit: 30, makeStream: factory(for: quiet))
        let intro = try XCTUnwrap(introRaw)
        XCTAssertEqual(intro.kind, .quiet)
        let riseRaw = await TransitionEnvelopeProbe.measureHead(timeLimit: 30, makeStream: factory(for: rising))
        let rise = try XCTUnwrap(riseRaw)
        XCTAssertEqual(rise.kind, .rising)
    }

    func testProbeReadsWhateverFormatTheDecoderReturns() async throws {
        let directory = try temporaryDirectory()
        let stereo = try tailFile("stereo48", in: directory, body: 30, total: 31, channels: 2, sampleRate: 48_000) { _ in nil }
        let measuredRaw = await TransitionEnvelopeProbe.measureTail(duration: 31, timeLimit: 30, makeStream: factory(for: stereo))
        let measured = try XCTUnwrap(measuredRaw)
        XCTAssertEqual(measured.character.kind, .coldEnd)
        // Block reduction follows the buffers' own rate.
        var builder = TransitionEnvelopeProbe.EnvelopeBuilder()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let data = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<4_800 { data[0][frame] = 0.5; data[1][frame] = 0.5 }
        builder.append(buffer)
        XCTAssertEqual(builder.levels.count, 5)
        XCTAssertEqual(builder.levels[0], -6.02, accuracy: 0.05)
        XCTAssertEqual(builder.decodedSeconds, 0.1, accuracy: 1e-9)
    }

    func testAFileThatIsNotCompleteOnThisDeviceIsNotProbed() async throws {
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: UserDefaults(suiteName: "AdaptiveTransition.\(UUID().uuidString)")!),
            activateAudioSession: { _ in }
        )
        let remote = Song(id: UUID().uuidString, title: "Far Away", duration: 200, fileFormat: .flac,
                          filePath: "/remote/far-away.flac", sourceID: "cloud-fixture")
        player.playbackMetadataSourceType = { _ in nil }
        let file = await player.completeLocalFileForProbe(remote)
        XCTAssertNil(file, "Nothing here may start a download or read a stream.")
    }

    func testProbeCostOnGeneratedFiles() async throws {
        let directory = try temporaryDirectory()
        var cases: [(String, URL)] = []
        cases.append(("WAV 44.1k 30s", try tailFile("a", in: directory, body: 29, total: 30, channels: 2) { _ in nil }))
        cases.append(("WAV 22.05k mono 10min", try tailFile("long", in: directory, body: 599, total: 600, sampleRate: 22_050) { _ in nil }))
        for (label, container) in [("FLAC 44.1k 30s", "flac"), ("AAC 44.1k 30s", "m4a")] {
            if let url = try? tailFile("c-\(container)", in: directory, body: 29, total: 30, container: container,
                                       channels: 2, ending: { _ in nil }) {
                cases.append((label, url))
            }
        }
        for (label, url) in cases {
            let duration = Double((try AVAudioFile(forReading: url)).length) / (try AVAudioFile(forReading: url)).fileFormat.sampleRate
            let started = ProcessInfo.processInfo.systemUptime
            let tail = await TransitionEnvelopeProbe.measureTail(duration: duration, timeLimit: 30, makeStream: factory(for: url))
            let tailMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
            let headStarted = ProcessInfo.processInfo.systemUptime
            let head = await TransitionEnvelopeProbe.measureHead(timeLimit: 30, makeStream: factory(for: url))
            let headMs = (ProcessInfo.processInfo.systemUptime - headStarted) * 1000
            print("PROBE_COST \(label): tail \(Int(tailMs)) ms (\(tail == nil ? "no result" : "ok")), head \(Int(headMs)) ms (\(head == nil ? "no result" : "ok"))")
            XCTAssertNotNil(tail, label)
        }
    }

    // MARK: - Settings

    func testKeepAlbumsSwitchDefaultsOnSurvivesOldPayloadsAndPersists() throws {
        XCTAssertTrue(PlaybackSettings().keepAlbumsAsMastered)
        // A payload written before the switch existed decodes with it on.
        let old = try JSONEncoder().encode(PlaybackSettings())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        object["keepAlbumsAsMastered"] = nil
        let decoded = try JSONDecoder().decode(
            PlaybackSettings.self, from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertTrue(decoded.keepAlbumsAsMastered)

        let suite = "AdaptiveTransition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackSettingsStore(defaults: defaults)
        store.keepAlbumsAsMastered = false
        XCTAssertFalse(store.snapshot().keepAlbumsAsMastered)
        XCTAssertFalse(PlaybackSettingsStore(defaults: defaults).keepAlbumsAsMastered)
        // It travels with the other playback settings through the settings search / actions.
        XCTAssertTrue(SettingsActionService.toggleIDs.contains("playback.keepAlbums"))
    }

    // MARK: - Decision cache

    private func playbackSettings(
        mode: CrossfadeMode = .smart,
        crossfade: Bool = true,
        keepAlbums: Bool = true
    ) throws -> PlaybackSettingsStore {
        let suite = "AdaptiveTransition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.outputMode = .effects
        settings.prewarmQueueCount = 0
        settings.audioCacheEnabled = false
        settings.replayGainEnabled = false
        settings.skipLeadingSilenceEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = crossfade
        settings.crossfadeMode = mode
        settings.crossfadeDuration = 1
        settings.keepAlbumsAsMastered = keepAlbums
        return settings
    }

    private func song(
        _ id: String, track: Int? = nil, album: String? = nil, path: String = "/tmp/x.wav", duration: TimeInterval = 200
    ) -> Song {
        Song(id: id, title: "Song \(id)", albumTitle: album, albumArtistName: album == nil ? nil : "Quiet Band",
             trackNumber: track, duration: duration, fileFormat: .wav, filePath: path, sourceID: "adaptive-fixture")
    }

    func testDecisionIsCachedPerBoundaryAndRecomputedWhenTheKeyChanges() throws {
        let settings = try playbackSettings()
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let first = song("a", track: 1, album: "Night Harbour")
        let second = song("b", track: 2, album: "Night Harbour")
        let third = song("c", track: 7, album: "Other")
        player.setQueue([first, second, third])
        player.shuffleEnabled = false
        player.currentSong = first

        let snapshot = settings.snapshot()
        let decided = try XCTUnwrap(player.cachedTransitionDecision(settings: snapshot))
        XCTAssertEqual(decided.decision?.rule, .masteredGapless)
        let sameAgain = try XCTUnwrap(player.cachedTransitionDecision(settings: snapshot))
        XCTAssertEqual(sameAgain.key, decided.key)
        XCTAssertEqual(sameAgain.nextEntryID, decided.nextEntryID)

        // A switch change is a new settings revision.
        settings.keepAlbumsAsMastered = false
        let off = try XCTUnwrap(player.cachedTransitionDecision(settings: settings.snapshot()))
        XCTAssertNotEqual(off.key, decided.key)
        XCTAssertEqual(off.decision?.rule, .smart)
        settings.keepAlbumsAsMastered = true

        // A probe result arriving is a new key too.
        player.transitionBoundary.tails["a"] = .measured(.init(
            character: .init(kind: .coldEnd, trailingSilence: 0), decodedEnd: 200
        ))
        player.transitionBoundary.heads["b"] = .measured(.init(kind: .immediate, riseTime: 0))
        player.transitionBoundary.probeEpoch += 1
        player.shuffleEnabled = true
        let shuffled = try XCTUnwrap(player.cachedTransitionDecision(settings: settings.snapshot()))
        XCTAssertNotEqual(shuffled.key, decided.key)
        XCTAssertNotEqual(shuffled.decision?.rule, .masteredGapless, "Shuffle never plays as mastered.")
        player.shuffleEnabled = false

        // Another successor is another boundary.
        player.setQueue([first, third, second])
        player.currentSong = first
        let moved = try XCTUnwrap(player.cachedTransitionDecision(settings: settings.snapshot()))
        XCTAssertNotEqual(moved.nextEntryID, decided.nextEntryID)
        XCTAssertNotEqual(moved.decision?.rule, .masteredGapless)
    }

    func testProbeCacheIsBounded() {
        var cache = TransitionBoundaryState.ProbeCache<Int>()
        for index in 0..<(TransitionBoundaryState.ProbeCache<Int>.capacity + 20) {
            cache["song-\(index)"] = .measured(index)
        }
        XCTAssertEqual(cache.count, TransitionBoundaryState.ProbeCache<Int>.capacity)
        XCTAssertNil(cache["song-0"])
        XCTAssertNotNil(cache["song-\(TransitionBoundaryState.ProbeCache<Int>.capacity + 19)"])
    }

    func testSuccessorChangeStartsTheProbesAndStoresTheResults() async throws {
        let directory = try temporaryDirectory()
        let endsCold = try tailFile("a", in: directory, body: 30, total: 31) { _ in nil }
        let opensAtOnce = try writeFile("b", in: directory, seconds: 12) { _ in self.db(-12) }
        let settings = try playbackSettings()
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        player.transitionBoundary.probeStartDelay = .milliseconds(10)
        player.transitionBoundary.fileResolverOverride = { URL(fileURLWithPath: $0.filePath) }
        let first = song("pa", path: endsCold.path, duration: 31)
        let second = song("pb", path: opensAtOnce.path, duration: 12)
        player.setQueue([first, second])
        player.shuffleEnabled = false
        player.currentSong = first
        player.duration = 31

        player.prefetchNextSong()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if case .measured? = player.transitionBoundary.tails["pa"],
               case .measured? = player.transitionBoundary.heads["pb"] { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .measured(let tail)? = player.transitionBoundary.tails["pa"],
              case .measured(let head)? = player.transitionBoundary.heads["pb"] else {
            return XCTFail("The probes did not report in time.")
        }
        XCTAssertEqual(tail.character.kind, .coldEnd)
        XCTAssertEqual(head.kind, .immediate)
        let decision = try XCTUnwrap(player.cachedTransitionDecision(settings: settings.snapshot())?.decision)
        XCTAssertEqual(decision.rule, .adaptive)
        XCTAssertLessThan(try XCTUnwrap(decision.plan).overlap, 0.5)
    }

    // MARK: - Ramp timing

    func testShortRampTimerStaysCloseToTenMilliseconds() async throws {
        final class Intervals: @unchecked Sendable {
            var values: [TimeInterval] = []
            var last = ProcessInfo.processInfo.systemUptime
        }
        let intervals = Intervals()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            Task { @MainActor in
                let now = ProcessInfo.processInfo.systemUptime
                intervals.values.append(now - intervals.last)
                intervals.last = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        try await Task.sleep(for: .seconds(1.5))
        timer.invalidate()
        let sorted = intervals.values.sorted()
        XCTAssertGreaterThan(sorted.count, 50)
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        print("RAMP_JITTER ticks=\(sorted.count) median=\(Int(sorted[sorted.count / 2] * 1000))ms p95=\(Int(p95 * 1000))ms max=\(Int((sorted.last ?? 0) * 1000))ms")
        XCTAssertLessThan(sorted.last ?? 0, 0.1, "A late tick must not leave a hole bigger than 100 ms.")
        // The elapsed-time clock lands on the right level whatever the ticks did.
        let clock = AdaptiveRampClock()
        XCTAssertEqual(clock.advance(now: 100), 0)
        XCTAssertEqual(clock.advance(now: 100.01), 0.01, accuracy: 1e-9)
        XCTAssertEqual(clock.advance(now: 100.05), 0.05, accuracy: 1e-9)
        XCTAssertEqual(clock.advance(now: 105), 0.30, accuracy: 1e-9, "A stall adds at most 0.25 s.")
    }

    // MARK: - Real transitions

    private final class VolumeLog: @unchecked Sendable {
        var samples: [(outgoing: Float, incoming: Float, songTime: TimeInterval, uptime: TimeInterval)] = []
    }

    /// Plays `first` into `second` with the given settings and reports how the
    /// boundary was crossed.
    private struct Crossing {
        var arrivedByGaplessBoundary: Bool
        var committedCrossfade: Bool
        /// Uptime and song clock when the song before the last one began to play.
        var outgoingStart: (uptime: TimeInterval, clock: TimeInterval) = (0, 0)
        var volumes: [(outgoing: Float, incoming: Float, songTime: TimeInterval, uptime: TimeInterval)]

        /// Where the outgoing song's own clock stood when the first ramp
        /// step ran: its clock at the start plus the time since.
        var songTimeAtRampStart: TimeInterval {
            guard let first = volumes.first else { return 0 }
            return outgoingStart.clock + (first.uptime - outgoingStart.uptime)
        }
    }

    /// Plays the queue from its first song until its last one has taken over.
    private func cross(
        _ queue: [Song],
        settings: PlaybackSettingsStore,
        directory: URL,
        before: (AudioPlayerService) -> Void = { _ in }
    ) async throws -> Crossing {
        let first = try XCTUnwrap(queue.first)
        let last = try XCTUnwrap(queue.last)
        #if targetEnvironment(simulator) || os(macOS)
        _ = AppServices.shared
        await Task.yield()
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        addTeardownBlock {
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("\(UUID().uuidString).json"))
        )
        defer { player.stop() }
        await Task.yield()
        player.playbackMetadataSourceType = { _ in .local }
        player.audioEngine.setVolume(0, persist: false)
        player.transitionBoundary.probeStartDelay = .seconds(600)
        let log = VolumeLog()
        player.transitionBoundary.rampObserver = { [weak player] outgoing, incoming in
            log.samples.append((outgoing, incoming, player?.interpolatedTime() ?? 0, ProcessInfo.processInfo.systemUptime))
        }
        before(player)
        player.setQueue(queue)
        player.shuffleEnabled = false
        player.repeatMode = .off
        await player.play(song: first)
        let started = Date()
        while !player.audioEngine.isActuallyPlaying, Date().timeIntervalSince(started) < 20 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let playID = player.playID
        let outgoingID = queue[queue.count - 2].id
        var outgoingStart: (uptime: TimeInterval, clock: TimeInterval) = (ProcessInfo.processInfo.systemUptime, 0)
        var sawOutgoing = player.currentSong?.id == outgoingID
        let deadline = Date().addingTimeInterval(40)
        while player.currentSong?.id != last.id, Date() < deadline {
            if !sawOutgoing, player.currentSong?.id == outgoingID {
                sawOutgoing = true
                outgoingStart = (ProcessInfo.processInfo.systemUptime, player.interpolatedTime())
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.currentSong?.id, last.id, "The successor never took over.")
        let crossing = Crossing(
            arrivedByGaplessBoundary: player.playID == playID,
            committedCrossfade: player.committedCrossfade != nil,
            volumes: log.samples
        )
        // Let a running ramp finish before the player goes away.
        let settle = Date().addingTimeInterval(5)
        while player.isCrossfading, Date() < settle { try await Task.sleep(for: .milliseconds(20)) }
        return Crossing(
            arrivedByGaplessBoundary: crossing.arrivedByGaplessBoundary,
            committedCrossfade: crossing.committedCrossfade,
            outgoingStart: outgoingStart,
            volumes: log.samples
        )
        #else
        throw XCTSkip("Plays real audio; runs on the simulator and the Mac.")
        #endif
    }

    private func albumTrack(_ file: URL, id: String, track: Int, duration: TimeInterval) -> Song {
        Song(id: id, title: "Track \(track)", albumTitle: "Night Harbour", albumArtistName: "Quiet Band",
             trackNumber: track, duration: duration, fileFormat: .wav, filePath: file.path, sourceID: "adaptive-fixture")
    }

    private func standalone(_ file: URL, id: String, duration: TimeInterval) -> Song {
        Song(id: id, title: "Song \(id)", duration: duration, fileFormat: .wav, filePath: file.path, sourceID: "adaptive-fixture")
    }

    private func tone(_ name: String, in directory: URL, seconds: Double, silence: Double = 0) throws -> URL {
        try writeFile(name, in: directory, seconds: seconds + silence) { $0 < silence ? 0 : self.db(-14) }
    }

    func testConsecutiveAlbumTracksArriveGaplessAndTheSwitchOffBringsTheBlendBack() async throws {
        let directory = try temporaryDirectory()
        let one = try tone("t1", in: directory, seconds: 4)
        let two = try tone("t2", in: directory, seconds: 8)
        let first = albumTrack(one, id: "album-1", track: 1, duration: 4)
        let second = albumTrack(two, id: "album-2", track: 2, duration: 8)

        let mastered = try await cross([first, second], settings: try playbackSettings(), directory: directory)
        XCTAssertTrue(mastered.arrivedByGaplessBoundary, "Same playID: the album boundary is the gapless one.")
        XCTAssertFalse(mastered.committedCrossfade)
        XCTAssertTrue(mastered.volumes.isEmpty, "No blend ran.")

        let blended = try await cross([first, second], settings: try playbackSettings(keepAlbums: false), directory: directory)
        XCTAssertFalse(blended.arrivedByGaplessBoundary)
        XCTAssertTrue(blended.committedCrossfade, "With the switch off the boundary crossfades as before.")
    }

    func testShuffleAndFixedModeNeverJoinAnAlbumAsMastered() async throws {
        let directory = try temporaryDirectory()
        let first = albumTrack(try tone("s1", in: directory, seconds: 4), id: "shuffle-1", track: 1, duration: 4)
        let second = albumTrack(try tone("s2", in: directory, seconds: 8), id: "shuffle-2", track: 2, duration: 8)
        let fixed = try await cross([first, second], settings: try playbackSettings(mode: .fixed), directory: directory)
        XCTAssertTrue(fixed.committedCrossfade)
        XCTAssertFalse(fixed.arrivedByGaplessBoundary)
    }

    func testAColdEndIntoAnImmediateOnsetUsesAShortBlendAndDoesNotFadeTheOutgoingSong() async throws {
        let directory = try temporaryDirectory()
        let first = standalone(try tone("c1", in: directory, seconds: 6), id: "cold-1", duration: 6)
        let second = standalone(try tone("c2", in: directory, seconds: 8), id: "cold-2", duration: 8)
        let crossing = try await cross([first, second], settings: try playbackSettings(), directory: directory) { player in
            player.transitionBoundary.tails["cold-1"] = .measured(.init(
                character: .init(kind: .coldEnd, trailingSilence: 0), decodedEnd: 6
            ))
            player.transitionBoundary.heads["cold-2"] = .measured(.init(kind: .immediate, riseTime: 0))
        }
        XCTAssertTrue(crossing.committedCrossfade)
        let volumes = crossing.volumes
        XCTAssertFalse(volumes.isEmpty, "The adaptive ramp must have run.")
        XCTAssertTrue(volumes.allSatisfy { $0.outgoing == 1 }, "The outgoing song keeps its last hit: no fade.")
        XCTAssertTrue(volumes.contains { $0.incoming == 1 }, "The incoming song enters at full level.")
        let length = (volumes.last?.uptime ?? 0) - (volumes.first?.uptime ?? 0)
        XCTAssertLessThan(length, 0.6, "A short overlap.")
        // The blend starts before the outgoing song's audible end and not long before it.
        let startedAt = crossing.songTimeAtRampStart
        XCTAssertGreaterThan(startedAt, 6 - 0.6)
        XCTAssertLessThan(startedAt, 6.2)
    }

    func testAnAdaptiveTriggerStillFiresAtTheRightMomentWhenTheSongWasBroughtInPastOpeningSilence() async throws {
        let directory = try temporaryDirectory()
        let opener = standalone(try tone("o1", in: directory, seconds: 3), id: "origin-0", duration: 3)
        // Two seconds of silence the transition into this song skips, then six of sound.
        let quiet = standalone(try tone("o2", in: directory, seconds: 6, silence: 2), id: "origin-1", duration: 8)
        let after = standalone(try tone("o3", in: directory, seconds: 8), id: "origin-2", duration: 8)
        let settings = try playbackSettings()
        settings.skipLeadingSilenceEnabled = true
        let crossing = try await cross([opener, quiet, after], settings: settings, directory: directory) { player in
            player.transitionBoundary.tails["origin-1"] = .measured(.init(
                character: .init(kind: .coldEnd, trailingSilence: 0), decodedEnd: 8
            ))
            player.transitionBoundary.heads["origin-2"] = .measured(.init(kind: .immediate, riseTime: 0))
        }
        // The song clock of `quiet` started at 2 s (its opening silence was
        // skipped); the plan is in that same song time, so the blend starts
        // shortly before 8 s of song time, not 2 s earlier or later.
        let startedAt = crossing.songTimeAtRampStart
        XCTAssertGreaterThan(startedAt, 8 - 0.6)
        XCTAssertLessThan(startedAt, 8.2)
    }

    func testASongWithoutAUsableProbeKeepsTodaysSmartPlan() async throws {
        let directory = try temporaryDirectory()
        let first = standalone(try tone("n1", in: directory, seconds: 6), id: "plain-1", duration: 6)
        let second = standalone(try tone("n2", in: directory, seconds: 8), id: "plain-2", duration: 8)
        let crossing = try await cross([first, second], settings: try playbackSettings(), directory: directory)
        XCTAssertTrue(crossing.committedCrossfade, "Without measurements the boundary is the smart crossfade it always was.")
        XCTAssertTrue(crossing.volumes.isEmpty, "Only an adaptive plan reports through the adaptive ramp.")
    }

    func testCrossfadeOffKeepsAnAlbumBoundaryOnTheOrdinaryPath() async throws {
        let directory = try temporaryDirectory()
        let first = albumTrack(try tone("k1", in: directory, seconds: 3), id: "off-1", track: 1, duration: 3)
        let second = albumTrack(try tone("k2", in: directory, seconds: 8), id: "off-2", track: 2, duration: 8)
        let settings = try playbackSettings(crossfade: false)
        let crossing = try await cross([first, second], settings: settings, directory: directory)
        XCTAssertFalse(crossing.committedCrossfade)
        XCTAssertTrue(crossing.volumes.isEmpty)
    }
}
