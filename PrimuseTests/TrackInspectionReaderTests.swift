import AVFoundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class TrackInspectionReaderTests: XCTestCase {
    private func fixture() throws -> (Song, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("inspection-\(UUID()).wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        let data = try XCTUnwrap(buffer.floatChannelData)
        buffer.frameLength = 48000
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for second in 0..<3 {
            for i in 0..<48000 {
                let level = second == 1 ? 0.2 : 0.9
                let value = Float(level * sin(2 * .pi * 1000 * Double(i) / 48000))
                data[0][i] = value
                data[1][i] = -value
            }
            try file.write(from: buffer)
        }
        return (Song(id: "cue", title: "Inspection", duration: 1, fileFormat: .wav,
                     filePath: url.path, sourceID: "test", cueStartTime: 1, cueEndTime: 2), url)
    }

    func testCueStaysWithinOneTrackAndDoesNotWriteToFile() async throws {
        let (song, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let result = try await TrackInspectionReader.inspect(url: url, song: song, budget: .init(dutyCycle: 1))
        XCTAssertEqual(result.duration, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(result.samplePeakDBFS), -13.98, accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(result.integratedLUFS), -13.98, accuracy: 0.1)
        XCTAssertEqual(try Data(contentsOf: url), original)
        var other = song
        other.cueStartTime = 2
        other.cueEndTime = 3
        XCTAssertFalse(TrackInspectionRequest(song: song).matches(other))
        let renderer = ImageRenderer(content: TrackInspectionDashboard(result: result, transcoded: false)
            .frame(width: 335).fixedSize(horizontal: false, vertical: true))
        XCTAssertNotNil(renderer.cgImage)
    }

    func testCompleteFileIncludesPartialFinalBuffer() async throws {
        var (song, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        song.duration = 3
        song.cueStartTime = nil
        song.cueEndTime = nil
        let result = try await TrackInspectionReader.inspect(url: url, song: song, budget: .init(dutyCycle: 1))
        XCTAssertEqual(result.duration, 3, accuracy: 1 / 48000)
        XCTAssertEqual(try XCTUnwrap(result.samplePeakDBFS), 20 * log10(0.9), accuracy: 0.02)
    }

    func testNoRemoteReadOrIncompleteResult() async throws {
        let (song, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/recording.wav"))
        do {
            _ = try await TrackInspectionReader.inspect(url: remote, song: song, budget: .init(dutyCycle: 1))
            XCTFail("Remote sources must be rejected before opening a decoder")
        } catch TrackInspection.Failure.unsupported {}
        var partial = song
        partial.cueEndTime = 6
        do {
            _ = try await TrackInspectionReader.inspect(url: url, song: partial, budget: .init(dutyCycle: 1))
            XCTFail("A truncated file must not yield whole-track statistics")
        } catch TrackInspection.Failure.incomplete {}
    }

    func testClosingQueuedInspectionDoesNotWaitForThermallyPausedTrack() async throws {
        let (song, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let (paused, signal) = AsyncStream<Void>.makeStream()
        let hot = SongScriptWorkBudget(dutyCycle: 1, thermalState: {
            signal.finish()
            return .serious
        })
        let first = Task {
            defer { signal.finish() }
            return try await TrackInspectionReader.inspect(url: url, song: song, budget: hot)
        }
        defer { first.cancel() }
        for await _ in paused {}
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            first.cancel()
        }
        defer { watchdog.cancel() }
        let budget = SongScriptWorkBudget(dutyCycle: 1)
        let queued = Task { try await TrackInspectionReader.inspect(url: url, song: song, budget: budget) }
        try await Task.sleep(for: .milliseconds(80))
        queued.cancel()
        do {
            _ = try await queued.value
            XCTFail("Cancelled work must not publish an analysis")
        } catch is CancellationError {}
        XCTAssertTrue(budget.isCancelled)
        XCTAssertFalse(hot.isCancelled)
        first.cancel()
        _ = await first.result
    }

    func testClosingInterruptsThermalWait() async throws {
        let (song, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = SongScriptWorkBudget(dutyCycle: 0.12, thermalState: { .serious })
        let work = Task { try await TrackInspectionReader.inspect(url: url, song: song, budget: budget) }
        try await Task.sleep(for: .milliseconds(80))
        let start = ContinuousClock.now
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("Closing must not publish a partial analysis")
        } catch is CancellationError {}
        XCTAssertTrue(budget.isCancelled)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }
}
