import AVFoundation
import Foundation
import Testing
@testable import PrimuseKit

@Suite("Asset PCM source cursor for local library visualizer")
struct AssetPCMSourceCursorTests {
    @Test("Time-synchronized PCM cursor reads tone window, handles backward/forward seeks, and detects silence")
    func timeSynchronizedToneAndSilenceWindows() async throws {
        let sampleRate = 44_100
        let url = try Self.makeToneThenSilenceWAV(sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let ring = SpectrumSampleRing(capacityPowerOfTwo: 17)
        var cursor = AssetPCMSourceCursor(asset: asset, track: track, sampleRate: Double(sampleRate))
        defer { cursor.cancel() }

        let opened = cursor.reopen(around: 0.25, ring: ring)
        #expect(opened)

        // At 0.30s the WAV carries a strong 440Hz sine tone.
        let rawToneEnd = cursor.advance(to: Int64(0.30 * Double(sampleRate)), ring: ring)
        let toneEnd = try #require(rawToneEnd)
        var window = [Float](repeating: 0, count: 1_024)
        window.withUnsafeMutableBufferPointer { ring.copyWindow(endingAt: toneEnd, count: 1_024, into: $0.baseAddress!) }
        let toneRMS = sqrt(window.reduce(Float(0)) { $0 + $1 * $1 } / Float(window.count))
        #expect(toneRMS > 0.2)

        // Jump forward into the silent second half (1.35s): cursor reopens and yields near-zero energy.
        let rawSilentEnd = cursor.advance(to: Int64(1.35 * Double(sampleRate)), ring: ring)
        let silentEnd = try #require(rawSilentEnd)
        window.withUnsafeMutableBufferPointer { ring.copyWindow(endingAt: silentEnd, count: 1_024, into: $0.baseAddress!) }
        let silentRMS = sqrt(window.reduce(Float(0)) { $0 + $1 * $1 } / Float(window.count))
        #expect(silentRMS < 0.01)

        // Seek backward to 0.20s: cursor reopens cleanly and recovers the tone energy.
        let rawSeekBackEnd = cursor.advance(to: Int64(0.20 * Double(sampleRate)), ring: ring)
        let seekBackEnd = try #require(rawSeekBackEnd)
        window.withUnsafeMutableBufferPointer { ring.copyWindow(endingAt: seekBackEnd, count: 1_024, into: $0.baseAddress!) }
        let seekBackRMS = sqrt(window.reduce(Float(0)) { $0 + $1 * $1 } / Float(window.count))
        #expect(seekBackRMS > 0.2)
    }

    private static func makeToneThenSilenceWAV(sampleRate: Int) throws -> URL {
        let totalFrames = sampleRate * 2 // 0..1s tone, 1..2s silence
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("asset-pcm-cursor-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 2,
            interleaved: false
        ))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)))
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let channels = try #require(buffer.floatChannelData)
        for index in 0..<totalFrames {
            let sample: Float
            if index < sampleRate {
                let t = Double(index) / Double(sampleRate)
                sample = Float(sin(2 * Double.pi * 440 * t) * 0.5)
            } else {
                sample = 0
            }
            channels[0][index] = sample
            channels[1][index] = sample
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
