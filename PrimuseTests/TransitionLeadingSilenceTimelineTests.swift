@preconcurrency import AVFoundation
import PrimuseKit
import XCTest
@testable import Primuse

/// A song that gapless or crossfade opens past its opening silence keeps its
/// own timeline: the clock starts at the skipped length, so lyrics and the
/// progress bar stay with what is heard.
@MainActor
final class TransitionLeadingSilenceTimelineTests: XCTestCase {
    private static let sampleRate = 48_000.0

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var trims: [TimeInterval] = []

        func note(_ event: String) { lock.withLock { events.append(event) } }
        func noteTrim(_ duration: TimeInterval) {
            lock.withLock {
                events.append("trim")
                trims.append(duration)
            }
        }
        var snapshot: (events: [String], trims: [TimeInterval]) { lock.withLock { (events, trims) } }
    }

    private func audioFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
    }

    /// `silence` seconds of digital silence followed by `tone` seconds of a sine.
    private func buffer(silence: TimeInterval, tone: TimeInterval) throws -> AVAudioPCMBuffer {
        let format = try audioFormat()
        let silentFrames = Int(silence * Self.sampleRate)
        let frames = silentFrames + Int(tone * Self.sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<frames {
                channels[channel][frame] = frame < silentFrames
                    ? 0
                    : Float(sin(2 * Double.pi * 440 * Double(frame) / Self.sampleRate) * 0.4)
            }
        }
        return buffer
    }

    private func stream(_ buffers: [AVAudioPCMBuffer]) -> AudioBufferStream {
        AudioBufferStreamFactory.make { continuation in
            let task = Task {
                do {
                    for buffer in buffers { try await continuation.send(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func seconds(_ buffers: [AVAudioPCMBuffer]) -> TimeInterval {
        buffers.reduce(0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
    }

    private func writeFile(_ name: String, in directory: URL, silence: TimeInterval, tone: TimeInterval) throws -> URL {
        let url = directory.appendingPathComponent(name).appendingPathExtension("wav")
        let file = try AVAudioFile(forWriting: url, settings: try audioFormat().settings)
        try file.write(from: try buffer(silence: silence, tone: tone))
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransitionLeadingSilence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func settings() throws -> PlaybackSettingsStore {
        let suite = "TransitionLeadingSilence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.outputMode = .effects
        settings.prewarmQueueCount = 0
        settings.audioCacheEnabled = false
        settings.replayGainEnabled = false
        settings.skipTrailingSilenceEnabled = false
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = false
        return settings
    }

    // MARK: - The trimming stream

    func testOpeningSilenceLengthIsReportedOnceBeforeAnyAudioIsDelivered() async throws {
        let log = EventLog()
        // 1.75 s of silence across four buffers, then audio.
        let source = stream([
            try buffer(silence: 0.5, tone: 0),
            try buffer(silence: 0.5, tone: 0),
            try buffer(silence: 0.5, tone: 0),
            try buffer(silence: 0.25, tone: 0.25),
            try buffer(silence: 0, tone: 0.5),
        ])
        let trimmed = AudioSilenceStream.trim(
            source,
            leading: true,
            trailing: false,
            onLeadingTrim: { log.noteTrim($0) }
        )
        var delivered: [AVAudioPCMBuffer] = []
        for try await buffer in trimmed {
            log.note("buffer")
            delivered.append(buffer)
        }

        let result = log.snapshot
        XCTAssertEqual(result.trims.count, 1)
        XCTAssertEqual(try XCTUnwrap(result.trims.first), 1.75, accuracy: 0.02)
        XCTAssertEqual(result.events.first, "trim", "The length must be known before the first buffer arrives.")
        XCTAssertEqual(seconds(delivered), 0.75, accuracy: 0.02)
    }

    func testAudioFromTheFirstSampleReportsNothingSkipped() async throws {
        let log = EventLog()
        let trimmed = AudioSilenceStream.trim(
            stream([try buffer(silence: 0, tone: 0.5)]),
            leading: true,
            trailing: false,
            onLeadingTrim: { log.noteTrim($0) }
        )
        var delivered: [AVAudioPCMBuffer] = []
        for try await buffer in trimmed { delivered.append(buffer) }
        XCTAssertEqual(log.snapshot.trims, [0])
        XCTAssertEqual(seconds(delivered), 0.5, accuracy: 0.001)
    }

    func testOnlyTheNewestStreamOfASongSetsItsSkippedLength() {
        let ledger = TransitionLeadingTrimLedger()
        let abandoned = ledger.begin(songID: "song")
        let current = ledger.begin(songID: "song")
        ledger.record(3, songID: "song", token: abandoned)
        XCTAssertEqual(ledger.duration(songID: "song"), 0)
        ledger.record(1.5, songID: "song", token: current)
        XCTAssertEqual(ledger.duration(songID: "song"), 1.5)
        ledger.record(3, songID: "song", token: abandoned)
        XCTAssertEqual(ledger.duration(songID: "song"), 1.5)
        _ = ledger.begin(songID: "song")
        XCTAssertEqual(ledger.duration(songID: "song"), 0, "A new stream starts from nothing skipped.")
        XCTAssertEqual(ledger.duration(songID: "other"), 0)
    }

    // MARK: - The stream a transition prepares

    func testPreparedSuccessorStartsItsTimelineWhereItsAudioStarts() async throws {
        let directory = try temporaryDirectory()
        let url = try writeFile("quiet-opening", in: directory, silence: 2, tone: 1)
        let settings = try settings()
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let song = Song(id: UUID().uuidString, title: "Harbor Lights", duration: 3, fileFormat: .wav,
                        filePath: url.path, sourceID: "transition-timeline-fixture")
        let outputFormat = try audioFormat()

        func deliveredSeconds(for song: Song) async throws -> TimeInterval {
            let prepared = await player.decodeStream(for: song, url: url, outputFormat: outputFormat, sourceStreamEpoch: 0)
            var delivered: [AVAudioPCMBuffer] = []
            for try await buffer in try XCTUnwrap(prepared) { delivered.append(buffer) }
            return seconds(delivered)
        }

        settings.skipLeadingSilenceEnabled = true
        let trimmedSeconds = try await deliveredSeconds(for: song)
        XCTAssertEqual(player.transitionTimelineStart(for: song), 2, accuracy: 0.03)
        XCTAssertEqual(player.transitionTimelineStart(for: song) + trimmedSeconds, 3, accuracy: 0.03,
                       "The clock must reach the song's real end when its audio ends.")

        // A playback range keeps the song's timeline: the range opens one
        // second in, one more second of silence is skipped.
        var ranged = song
        ranged.appliedPlaybackRange = AppliedSongPlaybackRange(start: 1, end: 3, songDuration: 3)
        ranged.duration = 3
        _ = try await deliveredSeconds(for: ranged)
        XCTAssertEqual(player.transitionTimelineStart(for: ranged), 2, accuracy: 0.03)

        settings.skipLeadingSilenceEnabled = false
        let wholeSeconds = try await deliveredSeconds(for: song)
        XCTAssertEqual(wholeSeconds, 3, accuracy: 0.03)
        XCTAssertEqual(player.transitionTimelineStart(for: song), 0, "Nothing skipped, nothing added.")
    }

    // MARK: - Real transitions

    func testGaplessAndCrossfadeKeepTheClockOnSongTimeAfterSkippingOpeningSilence() async throws {
        #if targetEnvironment(simulator) || os(macOS)
        _ = AppServices.shared
        await Task.yield()
        let historyWasSuspended = PlayHistoryStore.shared.isRecordingSuspended
        let scrobbleWasSuspended = ScrobbleService.shared.isSuspended
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        defer {
            PlayHistoryStore.shared.isRecordingSuspended = historyWasSuspended
            ScrobbleService.shared.isSuspended = scrobbleWasSuspended
        }
        let directory = try temporaryDirectory()
        let openingURL = try writeFile("opening", in: directory, silence: 0, tone: 3)
        let quietURL = try writeFile("quiet-opening", in: directory, silence: 2, tone: 6)

        func waitFor(_ label: String, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard condition() else {
                XCTFail("Timed out: \(label)")
                throw URLError(.timedOut)
            }
        }

        // (mode, skips opening silence, song time expected at the successor's first sample)
        let cases: [(String, Bool, TimeInterval)] = [
            ("gapless", true, 2),
            ("crossfade", true, 2),
            ("gapless", false, 0),
        ]
        for (mode, skipsOpeningSilence, expectedStart) in cases {
            let label = "\(mode) skip=\(skipsOpeningSilence)"
            let settings = try settings()
            settings.skipLeadingSilenceEnabled = skipsOpeningSilence
            settings.gaplessEnabled = mode == "gapless"
            settings.crossfadeEnabled = mode == "crossfade"
            settings.crossfadeMode = .fixed
            settings.crossfadeDuration = 1
            let player = AudioPlayerService(
                playbackSettings: settings,
                playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("\(UUID().uuidString).json"))
            )
            defer { player.stop() }
            await Task.yield()
            player.playbackMetadataSourceType = { _ in .local }
            player.audioEngine.setVolume(0, persist: false)
            let opening = Song(id: UUID().uuidString, title: "Morning Ferry", duration: 3, fileFormat: .wav,
                               filePath: openingURL.path, sourceID: "transition-timeline-fixture")
            let quiet = Song(id: UUID().uuidString, title: "Harbor Lights", duration: 8, fileFormat: .wav,
                             filePath: quietURL.path, sourceID: "transition-timeline-fixture")
            player.setQueue([opening, quiet])
            player.shuffleEnabled = false
            player.repeatMode = .off
            await player.play(song: opening)
            try await waitFor("\(label) first song") { player.audioEngine.isActuallyPlaying }
            let playID = player.playID

            try await waitFor("\(label) successor") { player.currentSong?.id == quiet.id }
            // The moment the successor takes over, its clock already reads
            // song time: 0 would put the lyrics two seconds behind the audio.
            XCTAssertGreaterThanOrEqual(player.currentTime, expectedStart - 0.05, label)
            XCTAssertLessThan(player.currentTime, expectedStart + 1.5, label)
            if mode == "gapless" {
                XCTAssertEqual(player.playID, playID, "\(label): the successor must arrive through the gapless boundary.")
                XCTAssertEqual(player.audioEngine.timelineOrigin, expectedStart, accuracy: 0.05, label)
            } else {
                XCTAssertNotNil(player.committedCrossfade, "\(label): the successor must arrive through a crossfade.")
            }

            // And it keeps running on song time from there.
            let activatedAt = Date()
            try await waitFor("\(label) progress") {
                player.syncPlaybackProgressFromEngine()
                return player.audioEngine.isActuallyPlaying && player.currentTime > expectedStart + 0.5
            }
            let elapsed = Date().timeIntervalSince(activatedAt)
            XCTAssertEqual(player.currentSong?.id, quiet.id, label)
            XCTAssertLessThan(player.currentTime, expectedStart + elapsed + 1.5, label)
            print("TRANSITION_TIMELINE \(label) currentTime=\(player.currentTime) elapsed=\(elapsed)")

            // "Previous" asks how much of the song was heard, not where its
            // clock stands; a seek restarts the clock at its target.
            try await waitFor("\(label) settled") { !player.isCrossfading }
            XCTAssertEqual(player.currentTransitionOpeningSkip, expectedStart, accuracy: 0.05, label)
            player.seek(to: 4, startPlaying: true)
            try await waitFor("\(label) seek") {
                !player.isLoading && player.audioEngine.isActuallyPlaying && player.currentTime >= 4
            }
            XCTAssertEqual(player.currentTransitionOpeningSkip, 0, label)
            XCTAssertLessThan(player.currentTime, 6, label)
        }
        #else
        throw XCTSkip("Plays real audio; runs on the simulator and the Mac.")
        #endif
    }
}
