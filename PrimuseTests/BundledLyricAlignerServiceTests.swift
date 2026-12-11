import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

final class BundledLyricAlignerServiceTests: XCTestCase {
    func testBundledModelIsCompiledAndAvailableInHostBundle() throws {
        let modelURL = try XCTUnwrap(
            BundledLyricAlignerService.locateBundledModelURL(),
            "Expected PrimuseLyricAligner.mlmodelc to be compiled into the app bundle"
        )
        XCTAssertEqual(modelURL.pathExtension, "mlmodelc")
        XCTAssertTrue(BundledLyricAlignerService.isAvailable)
        XCTAssertEqual(
            BundledLyricAlignerService.stageOneCacheVersionTag,
            BundledLyricAlignerService.modelVersion
        )
    }

    func testNeuralInferenceProducesCalibratedSilenceAndFallbackBehavior() async throws {
        // 3.5 s of silence exercises multi-window overlap-add stitching (2 overlapping 3.0 s windows).
        let silence = [Float](repeating: 0, count: 56_000)
        let maybePredictions = await BundledLyricAlignerService.shared.predictTrack(samples: silence, sampleRate: 16_000)
        let predictions = try XCTUnwrap(
            maybePredictions,
            "Bundled neural aligner should produce predictions for 16 kHz mono audio"
        )
        XCTAssertEqual(predictions.frameCount, 350)
        XCTAssertEqual(predictions.frameDuration, 0.01, accuracy: 1e-9)
        XCTAssertTrue(predictions.onsetProbabilities.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        XCTAssertTrue(predictions.vocalActivityProbabilities.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })

        let meanVocal = predictions.vocalActivityProbabilities.reduce(0, +) / Float(predictions.frameCount)
        XCTAssertLessThan(meanVocal, 0.35, "Pure silence should produce low vocal activity probability")

        let analysis = await BundledLyricAlignerService.shared.analyzeVocalProfile(
            samples: silence,
            sampleRate: 16_000
        )
        XCTAssertTrue(analysis.usedNeuralModel)
        XCTAssertEqual(analysis.profile.fftSize, 0)
        XCTAssertEqual(analysis.profile.time(for: 0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(analysis.profile.frameCount, 350)
        XCTAssertTrue(analysis.profile.onsets.isEmpty)

        let envelope = await BundledLyricAlignerService.shared.analyzeOffsetEnvelope(
            samples: silence,
            sampleRate: 16_000
        )
        XCTAssertEqual(envelope.energyDB.count, 350)
        XCTAssertEqual(envelope.firstFrameTime, 0.0, accuracy: 1e-9)
        XCTAssertEqual(envelope.frameDuration, 0.01, accuracy: 1e-9)

        // Unsupported sample rate transparently falls back to pure DSP.
        let non16k = [Float](repeating: 0, count: 4_096)
        let fallback = await BundledLyricAlignerService.shared.analyzeVocalProfile(
            samples: non16k,
            sampleRate: 44_100
        )
        XCTAssertFalse(fallback.usedNeuralModel)
    }

    func testStreamingPrefixNamingAndTruncatedWAVLoaderCleanup() throws {
        let plain = URL(fileURLWithPath: "/tmp/primuse-align-prefix-1234.mp3")
        let plainParsed = StreamingLyricsPrefixNaming.parse(url: plain)
        XCTAssertTrue(plainParsed.isTruncatedPrefix)
        XCTAssertNil(plainParsed.maxDurationCap)

        let capped = URL(fileURLWithPath: "/tmp/primuse-align-prefix-cap4250-abcd.m4a")
        let cappedParsed = StreamingLyricsPrefixNaming.parse(url: capped)
        XCTAssertTrue(cappedParsed.isTruncatedPrefix)
        let cap = try XCTUnwrap(cappedParsed.maxDurationCap)
        XCTAssertEqual(cap, 4.25, accuracy: 1e-6)

        let normal = URL(fileURLWithPath: "/tmp/ordinary-cache-file.mp3")
        XCTAssertFalse(StreamingLyricsPrefixNaming.parse(url: normal).isTruncatedPrefix)

        // Write a valid 2.5 s 16 kHz mono WAV whose header claims 10.0 s (simulating a truncated streaming prefix)
        // and verify WordLyricsAudioLoader decodes the buffered prefix cleanly and removes the temp file.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-align-prefix-\(UUID().uuidString).wav")
        let sampleRate: UInt32 = 16_000
        let actualSamples = 40_000 // 2.5 s
        let claimedDataBytes: UInt32 = 160_000 * 2 // 10.0 s claimed in header
        var wav = Data()
        func appendU32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }
        wav.append(contentsOf: "RIFF".utf8)
        appendU32(36 + claimedDataBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // mono
        appendU32(sampleRate)
        appendU32(sampleRate * 2)
        appendU16(2)
        appendU16(16)
        wav.append(contentsOf: "data".utf8)
        appendU32(claimedDataBytes)
        var pcm = [Int16](repeating: 0, count: actualSamples)
        for i in 0..<actualSamples {
            pcm[i] = Int16(sin(2.0 * Double.pi * 220.0 * Double(i) / 16_000.0) * 8_000.0)
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: tempURL)

        let song = Song(
            id: "test-stream-prefix-\(UUID().uuidString)",
            title: "港湾灯火",
            albumTitle: "测试专辑",
            artistName: "测试歌手",
            duration: 10.0,
            fileFormat: .wav,
            filePath: "/music/harbor.wav",
            sourceID: "test-source",
            fileSize: Int64(36 + claimedDataBytes)
        )
        let loaded = try WordLyricsAudioLoader.load(
            song: song,
            audioFile: KaraokeAudioFile(url: tempURL, removeAfterDecoding: true)
        )
        XCTAssertTrue(loaded.isTruncatedPrefix)
        XCTAssertEqual(loaded.sampleRate, 16_000, accuracy: 1e-6)
        let decodedSec = Double(loaded.samples.count) / loaded.sampleRate
        XCTAssertGreaterThan(decodedSec, 2.0)
        XCTAssertLessThan(decodedSec, 3.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "Temporary prefix snapshot must be deleted after decoding")
    }

    func testBackgroundGateSuppressesCoreMLPredictionAndPrefixSnapshotThrottleLimitsDiskChurn() async throws {
        defer {
            WordLyricsAlignmentRuntimeGate.shared.setTestingForegroundOverride(nil)
            WordLyricsAlignmentRuntimeGate.shared.setTestingThermalOverride(nil)
        }

        // 1. Background state on iOS must suppress Core ML submission to avoid Metal SIGABRT & background CPU kills.
        WordLyricsAlignmentRuntimeGate.shared.setTestingForegroundOverride(false)
        XCTAssertFalse(WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted)
        XCTAssertThrowsError(try WordLyricsAlignmentRuntimeGate.shared.checkCanSubmitCoreMLPrediction())

        let silence = [Float](repeating: 0, count: 32_000)
        let suppressed = await BundledLyricAlignerService.shared.predictTrack(samples: silence, sampleRate: 16_000)
        XCTAssertNil(suppressed, "Core ML prediction must not run while foreground gate is closed")

        WordLyricsAlignmentRuntimeGate.shared.setTestingForegroundOverride(true)
        XCTAssertTrue(WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted)
        let restored = await BundledLyricAlignerService.shared.predictTrack(samples: silence, sampleRate: 16_000)
        XCTAssertNotNil(restored, "Core ML prediction must resume once foreground gate reopens")

        // 2. Progressive prefix snapshot throttle must reject rapid/tiny growth and allow large growth or whole-file completion.
        let maxBytes: Int64 = 32 * 1024 * 1024
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 512 * 1024,
                maxBytes: maxBytes,
                nowUptime: 100.0,
                previous: nil
            )
        )
        let firstPass = StreamingLyricsPrefixThrottlePolicy.SnapshotRecord(
            copiedBytes: 512 * 1024,
            uptime: 100.0,
            isWholeFile: false
        )
        XCTAssertFalse(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 8 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 103.0,
                previous: firstPass
            ),
            "Prefix pass within 12s cooldown must be skipped"
        )
        XCTAssertFalse(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 120.0,
                previous: firstPass
            ),
            "Prefix pass with < 4 MiB growth must be skipped"
        )
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 5 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 115.0,
                previous: firstPass
            ),
            "Prefix pass after >= 12s and >= 4 MiB new audio should run"
        )
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: true,
                copyBytes: 6 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 102.0,
                previous: firstPass
            ),
            "Whole-file completion must upgrade immediately without waiting for prefix cooldown"
        )
    }
}
