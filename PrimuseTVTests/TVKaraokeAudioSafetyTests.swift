#if os(tvOS)
import AVFoundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVKaraokeAudioSafetyTests: XCTestCase {
    func testStemRemovalDuringPauseAndSettingsLockContentionNeverUsesStaleStem() throws {
        let processor = TVKaraokeProcessor()
        let renderer = TVKaraokeTapRenderer(processor: processor)
        let rate = 44_100.0
        let frames = 4_096
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        renderer.configure(format: format.streamDescription.pointee, maxFrames: frames)

        let vocalSignal = (0..<frames).map { Float(sin(Double($0) * 0.13) * 0.4) }
        do {
            let track = TVKaraokeStemTrack(songID: "song-1", left: vocalSignal, right: vocalSignal, sampleRate: rate)
            processor.setStem(track)
        }
        processor.update(.init(isActive: true, reduction: 1, capturesVocal: false, bypassesVocalReduction: false))

        // First render pass uses the active stem and populates `cachedSettings`.
        let firstBuffer = try makeStereoBuffer(format: format, frames: frames, fill: { vocalSignal[$0] })
        renderer.process(bufferList: firstBuffer.mutableAudioBufferList, frameCount: frames, startOfStream: true, sourceTime: 0)
        XCTAssertTrue(processor.isProcessing)

        // Simulate >2s pause followed by stem removal; stem is freed immediately because no render is in flight.
        XCTAssertFalse(processor.setStem(nil))
        XCTAssertFalse(processor.hasActiveStem)
        XCTAssertEqual(processor.retiredStemCount, 0)

        // Simulate 50 ms MainActor `applySettings()` lock contention on the very first resume callback.
        // The render callback misses `settings.withLockIfAvailable` and must NEVER touch any stale pointer.
        let backing = (0..<frames).map { Float(cos(Double($0) * 0.19) * 0.25) }
        let resumedBuffer = try makeStereoBuffer(format: format, frames: frames, fill: { backing[$0] })
        processor.withSettingsLockHeldForTesting {
            renderer.process(bufferList: resumedBuffer.mutableAudioBufferList, frameCount: frames, startOfStream: false, sourceTime: 0)
        }

        // With stem cleared, audio must stay finite and match valid non-stem processing (never crashed / corrupted).
        let outLeft = Array(UnsafeBufferPointer(start: resumedBuffer.floatChannelData![0], count: frames))
        XCTAssertTrue(outLeft.allSatisfy(\.isFinite))
    }

    func testInFlightRenderPinsRetiredStemUntilNonRTReclaim() throws {
        let processor = TVKaraokeProcessor()
        weak var weakTrack: TVKaraokeStemTrack?

        let leaseID: UInt64
        do {
            let samples = [Float](repeating: 0.25, count: 1_024)
            let track = TVKaraokeStemTrack(songID: "pinned", left: samples, right: samples, sampleRate: 44_100)
            weakTrack = track
            XCTAssertFalse(processor.setStem(track))
            leaseID = try XCTUnwrap(processor.beginStemReadForTesting())
            // Removing the stem while pinned must retire it rather than freeing it under the reader.
            XCTAssertTrue(processor.setStem(nil))
        }

        XCTAssertNotNil(weakTrack, "In-flight render callback must keep stem alive")
        XCTAssertEqual(processor.retiredStemCount, 1)
        XCTAssertFalse(processor.hasActiveStem)

        // Ending the read on the realtime side must NOT deallocate the track on the audio thread.
        processor.endStemReadForTesting(id: leaseID)
        XCTAssertNotNil(weakTrack, "Stem deallocation must stay deferred off the realtime thread")
        XCTAssertEqual(processor.retiredStemCount, 1)

        // Non-realtime reclaim releases the finished retired stem cleanly.
        XCTAssertFalse(processor.reclaimRetiredStems())
        XCTAssertEqual(processor.retiredStemCount, 0)
        XCTAssertNil(weakTrack, "Non-realtime reclaim must free finished retired stems")
    }

    func testOversizedBufferExceedingVocalCapacitySubtractsAcrossAllChunks() throws {
        let processor = TVKaraokeProcessor()
        let renderer = TVKaraokeTapRenderer(processor: processor)
        let rate = 44_100.0
        // `configure` allocates `vocalCapacity = max(4_096, maxFrames)` = 4_096.
        let configuredMax = 1_024
        let oversizedFrames = 10_000
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        renderer.configure(format: format.streamDescription.pointee, maxFrames: configuredMax)

        let totalFrames = oversizedFrames * 2
        let lead = (0..<totalFrames).map { Float(sin(2 * Double.pi * 441 * Double($0) / rate) * 0.4) }
        let backing = (0..<totalFrames).map { Float(cos(2 * Double.pi * 1_100 * Double($0) / rate) * 0.2) }
        let track = TVKaraokeStemTrack(songID: "oversized", left: lead, right: lead, sampleRate: rate)
        processor.setStem(track)
        processor.update(.init(isActive: true, reduction: 1, capturesVocal: true, bypassesVocalReduction: false))

        // First pass ramps `stemGain` from 0 -> 1 across `oversizedFrames`.
        let warmup = try makeStereoBuffer(format: format, frames: oversizedFrames) { lead[$0] + backing[$0] }
        renderer.process(bufferList: warmup.mutableAudioBufferList, frameCount: oversizedFrames, startOfStream: true, sourceTime: 0)

        // Second pass runs at steady `stemGain == 1` across `oversizedFrames` (> 2x vocalCapacity).
        let second = try makeStereoBuffer(format: format, frames: oversizedFrames) {
            let idx = oversizedFrames + $0
            return lead[idx] + backing[idx]
        }
        renderer.process(
            bufferList: second.mutableAudioBufferList,
            frameCount: oversizedFrames,
            startOfStream: false,
            sourceTime: Double(oversizedFrames) / rate
        )

        let outLeft = second.floatChannelData![0]
        let outRight = second.floatChannelData![1]
        for i in 0..<oversizedFrames {
            let expected = backing[oversizedFrames + i]
            XCTAssertEqual(outLeft[i], expected, accuracy: 0.001, "Left mismatch at frame \(i)")
            XCTAssertEqual(outRight[i], expected, accuracy: 0.001, "Right mismatch at frame \(i)")
        }
        XCTAssertNotNil(processor.vocalRing.readLatest(4_096))
        processor.setStem(nil)
    }

    func testStreamingTVStemDecodeResamplesMultiChunkPayloadWithoutTailTruncation() throws {
        let sourceRate = 44_100.0
        let targetRate = 48_000.0
        let sourceFrames = 111_117 // ~2.52s, spanning >13 converter chunks
        let left = (0..<sourceFrames).map { Float(sin(2 * Double.pi * 437 * Double($0) / sourceRate) * 0.45) }
        let right = (0..<sourceFrames).map { Float(cos(2 * Double.pi * 773 * Double($0) / sourceRate) * 0.35) }
        let encoded = KaraokeStemFile.encode(left: left, right: right, sampleRate: sourceRate)

        let decoded = try XCTUnwrap(TVKaraokeStemTrack.decode(from: encoded, songID: "resample-tail", targetSampleRate: targetRate))
        let expectedFrames = Int((Double(sourceFrames) * targetRate / sourceRate).rounded())
        XCTAssertEqual(decoded.frames, expectedFrames, accuracy: 32)
        XCTAssertEqual(decoded.sampleRate, targetRate)

        // Verify tail samples near the end are not silently truncated or zeroed out.
        let tailStart = decoded.frames - 4_000
        var tailEnergy = 0.0
        for i in tailStart..<decoded.frames {
            let sample = Double(decoded.samples[2 * i]) / 32_767
            tailEnergy += sample * sample
        }
        XCTAssertGreaterThan(sqrt(tailEnergy / 4_000), 0.2)

        // Verify direct file load at both native 44.1 kHz (mmap fast path) and 48 kHz (chunked resample).
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("tv-stem-\(UUID()).kvst")
        try encoded.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let nativeLoaded = try XCTUnwrap(TVKaraokeStemTrack.load(fromFileAt: tempURL, songID: "native", targetSampleRate: sourceRate))
        XCTAssertEqual(nativeLoaded.frames, sourceFrames)
        XCTAssertEqual(Float(nativeLoaded.samples[2 * 50_000]) / 32_767, left[50_000], accuracy: 1.0 / 32_767)
        XCTAssertEqual(Float(nativeLoaded.samples[2 * (sourceFrames - 1) + 1]) / 32_767, right[sourceFrames - 1], accuracy: 1.0 / 32_767)

        let resampledLoaded = try XCTUnwrap(TVKaraokeStemTrack.load(fromFileAt: tempURL, songID: "48k", targetSampleRate: targetRate))
        XCTAssertEqual(resampledLoaded.frames, decoded.frames)
        XCTAssertEqual(resampledLoaded.samples[2 * 20_000], decoded.samples[2 * 20_000])
    }

    private func makeStereoBuffer(
        format: AVAudioFormat,
        frames: Int,
        fill: (Int) -> Float
    ) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let left = try XCTUnwrap(buffer.floatChannelData)[0]
        let right = try XCTUnwrap(buffer.floatChannelData)[1]
        for i in 0..<frames {
            let value = fill(i)
            left[i] = value
            right[i] = value
        }
        return buffer
    }
}
#endif
