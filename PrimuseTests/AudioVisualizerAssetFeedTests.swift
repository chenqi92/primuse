import AVFoundation
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AudioVisualizerAssetFeedTests: XCTestCase {
    private final class PlaybackClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var position = AudioVisualizerService.AssetPlaybackPosition(time: 0.15, isPlaying: true)

        func get() -> AudioVisualizerService.AssetPlaybackPosition {
            lock.withLock { position }
        }

        func set(time: TimeInterval, isPlaying: Bool = true) {
            lock.withLock {
                position = AudioVisualizerService.AssetPlaybackPosition(time: time, isPlaying: isPlaying)
            }
        }
    }

    func testLocalAssetFeedProducesRealtimeSpectrumAndResetsOnRelease() async throws {
        let wavURL = try Self.writeTestToneWAV()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let visualizer = AudioVisualizerService()
        visualizer.setPacing(.paced(interval: 1.0 / 60.0))
        let owner = UUID()
        let clock = PlaybackClockBox()

        let acquired = visualizer.acquireAsset(
            owner: owner,
            assetURL: wavURL,
            feed: .spectrum,
            positionProvider: { clock.get() }
        )
        XCTAssertTrue(acquired)

        let deadline = ContinuousClock.now + .seconds(3)
        while !visualizer.bandLevels.contains(where: { $0 > 0.08 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            visualizer.bandLevels.contains(where: { $0 > 0.08 }),
            "Expected non-zero realtime FFT bands for local asset playback, got \(visualizer.bandLevels)"
        )

        // Seek backward and verify reader reopens cleanly and continues producing spectrum.
        clock.set(time: 0.05, isPlaying: true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(visualizer.bandLevels.contains(where: { $0 > 0.05 }))

        visualizer.release(owner: owner)
        XCTAssertTrue(visualizer.bandLevels.allSatisfy { $0 == 0 })
    }

    private static func writeTestToneWAV() throws -> URL {
        let sampleRate = 44_100
        let frameCount = sampleRate // 1.0s
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-asset-test-\(UUID().uuidString).wav")

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 2,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let bass = sin(2 * Double.pi * 110 * t) * 0.45
            let mid = sin(2 * Double.pi * 880 * t) * 0.35
            let sample = Float(bass + mid)
            channels[0][i] = sample
            channels[1][i] = sample
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
