import AVFoundation
import CoreML
import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

final class BundledLyricAlignerServiceTests: XCTestCase {
    #if !os(tvOS)
    func testLegacyCTCPackAvoidsGPUAndReadsCachedTimingAfterInterruptedCPURetry() throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            WordLyricsAlignmentDiskCache.clearAll(in: directory)
        }
        let pack = LyricsAlignmentModel.Located(
            manifest: WordLyricsAlignmentManifest(version: "test-v1", preferredComputeUnits: "cpuAndGPU"),
            modelURL: directory, vocabularyURL: directory
        )
        typealias Selection = WordLyricsAlignmentService.ModelSelection
        for (process, expected) in [("first", MLComputeUnits.cpuAndNeuralEngine), ("second", .cpuOnly)] {
            XCTAssertEqual(Selection(pack, defaults: defaults).active, pack)
            let attempt = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
                keys: WordLyricsAlignmentModelLoadGuard.keys, preferred: pack.manifest.preferredComputeUnits,
                processToken: process, cpuFallbackScope: pack.cpuFallbackScope, defaults: defaults
            )
            XCTAssertEqual(WordLyricsAlignmentModelLoadGuard.mapUnits(attempt.choice), expected)
        }

        let recovered = Selection(pack, defaults: defaults)
        XCTAssertNil(recovered.active)
        for tier in [WordTimingTier.audioDSP, .ctcMix, .audioDSPVocal, .ctcVocal] {
            let overlay = WordLyricsTimingOverlay(
                tier: tier, lyricsFingerprint: "test-fp",
                syllablesByLineID: ["line": [LyricSyllable(text: "星", start: 1, end: 2)]], isPartial: false
            )
            let key = WordLyricsAlignmentService.cacheVersionKey(
                tier: tier, modelVersion: tier.usesCTCModel ? pack.manifest.version : nil
            )
            WordLyricsAlignmentDiskCache.save(overlay, songKey: id, versionKey: key, in: directory)
            XCTAssertEqual(recovered.cachedOverlay(
                songKey: id, fingerprint: "test-fp", hasStem: tier == .ctcVocal || tier == .audioDSPVocal,
                in: directory
            ), overlay)
        }
        XCTAssertNil(recovered.cachedOverlay(songKey: id, fingerprint: "other", hasStem: false, in: directory))
    }
    #endif

    #if !os(macOS)
    @MainActor
    func testLargeModelIsNotOfferedButTimingItSavedStaysInUse() throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        // Even a local copy that Debug builds would accept changes nothing here.
        setenv("PRIMUSE_LYRICS_ALIGNMENT_MODEL", directory.path, 1)
        defer {
            unsetenv("PRIMUSE_LYRICS_ALIGNMENT_MODEL")
            WordLyricsAlignmentDiskCache.clearAll(in: directory)
        }
        XCTAssertFalse(LyricsAlignmentModel.isSystemSupported)
        let service = WordLyricsAlignmentService.shared
        service.downloadModel()
        XCTAssertEqual(service.modelState, .unsupportedSystem)

        let selection = WordLyricsAlignmentService.ModelSelection(nil)
        XCTAssertNil(selection.active)
        // From the bundled model first, then the better timing an earlier release saved for the same song.
        for (tier, version) in [
            (WordTimingTier.audioDSP, nil), (.ctcMix, "omniasr-ctc-300m-v2-int8-v1"),
            (.audioDSPVocal, nil), (.ctcVocal, "omniasr-ctc-300m-v2-int8-v1"),
        ] as [(WordTimingTier, String?)] {
            let overlay = WordLyricsTimingOverlay(
                tier: tier, lyricsFingerprint: "test-fp",
                syllablesByLineID: ["line": [LyricSyllable(text: "舟", start: 1, end: 2)]], isPartial: false
            )
            WordLyricsAlignmentDiskCache.save(
                overlay, songKey: id,
                versionKey: WordLyricsAlignmentService.cacheVersionKey(tier: tier, modelVersion: version), in: directory
            )
            XCTAssertEqual(selection.cachedOverlay(
                songKey: id, fingerprint: "test-fp", hasStem: tier == .audioDSPVocal || tier == .ctcVocal, in: directory
            ), overlay)
        }
    }

    func testRetiredModelPackIsRemovedOncePerBuildAndTriedAgainAfterAFailure() async throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let keys = WordLyricsAlignmentModelLoadGuard.keys
        defaults.set(["process": "earlier"], forKey: keys.pendingKey)
        defaults.set("os", forKey: keys.cpuOnlySystemKey)
        var isInstalled = true
        var fails = true
        var checks = 0
        var removals = 0
        func launch(_ build: String) async {
            await RetiredLyricsAlignmentPack.removeIfInstalled(build: build, defaults: defaults, isInstalled: {
                checks += 1
                return isInstalled
            }, remove: {
                removals += 1
                if fails { throw WordLyricsAlignmentError.modelUnavailable }
                isInstalled = false
            })
        }

        await launch("153")
        XCTAssertEqual(removals, 1)
        XCTAssertNil(defaults.object(forKey: RetiredLyricsAlignmentPack.checkedBuildKey))
        XCTAssertNotNil(defaults.object(forKey: keys.pendingKey))

        fails = false
        await launch("153")
        XCTAssertEqual(removals, 2)
        XCTAssertFalse(isInstalled)
        XCTAssertEqual(defaults.string(forKey: RetiredLyricsAlignmentPack.checkedBuildKey), "153")
        XCTAssertNil(defaults.object(forKey: keys.pendingKey))
        XCTAssertNil(defaults.object(forKey: keys.cpuOnlySystemKey))

        let checksUntilDone = checks
        await launch("153")
        XCTAssertEqual(checks, checksUntilDone, "The same build does not ask for the pack again once it is gone")

        isInstalled = true
        await launch("154")
        XCTAssertEqual(removals, 3, "An update removes a download the system finished late")
        XCTAssertFalse(isInstalled)

        await launch("155")
        XCTAssertEqual(removals, 3, "A device without the pack removes nothing")
        XCTAssertEqual(defaults.string(forKey: RetiredLyricsAlignmentPack.checkedBuildKey), "155")
    }
    #endif

    @MainActor
    func testTrackChangeDuringInitialModelLookupOnlyRequestsAudioForCurrentSong() async throws {
        let service = WordLyricsAlignmentService.shared
        let lines = [LyricLine(id: "test", timestamp: 0.1, text: "星港的纸鸢")]
        var reads = [String]()
        let songs = ["晨雾", "星港"].map { title in
            Song(id: UUID().uuidString, title: title, duration: 5, fileFormat: .wav,
                 filePath: "/test/\(title).wav", sourceID: "alignment", fileSize: 160_000)
        }
        for song in [songs[0], songs[1], songs[1]] {
            service.alignIfNeeded(song: song, lines: lines) {
                reads.append(song.id)
                return nil
            }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while reads.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reads, [songs[1].id])
    }

    func testHighRateCUEIsConsistentAcrossFileDecoders() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 120_000))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<Int(buffer.frameLength) {
            channels[0][i] = Float(i % 229) / 256
            channels[1][i] = Float(i % 227) / 256
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let reference = try WordLyricsAudioLoader.decodeWithAVAudioFile(url: url, start: 0.125, end: 1.125)
        XCTAssertEqual(reference.count, 16_000)
        XCTAssertTrue(reference.contains { abs($0) > 0.01 })
        for decode in [WordLyricsAudioLoader.decodeWithFFmpeg, WordLyricsAudioLoader.decodeWithSFB] {
            let actual = try decode(url, 0.125, 1.125)
            XCTAssertEqual(actual.count, reference.count)
            XCTAssertLessThan(zip(actual, reference).map { abs($0 - $1) }.max() ?? .infinity, 1e-5)
        }
    }

    func testHighRatePacketsKeepOnlyFilterHistoryAndRespectCueAndDuration() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 192_000,
                                                 channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        buffer.frameLength = buffer.frameCapacity
        let data = try XCTUnwrap(buffer.int16ChannelData)[0]
        for i in 0..<12_000 {
            data[i * 2] = Int16(i % 400 * 50)
            data[i * 2 + 1] = -data[i * 2]
        }
        var collector = WordLyricsAudioLoader.PCMWindowCollector(start: 0.125, end: 0.625, maxDuration: 0.5)
        for packet in 1...10 {
            XCTAssertEqual(try collector.append(buffer), packet == 10)
            XCTAssertLessThanOrEqual(collector.bufferedSourceFrames, 24)
        }
        let mono = try collector.finish()
        XCTAssertEqual(mono.count, 8_000)
        XCTAssertTrue(mono.allSatisfy { abs($0) < 1e-6 }, "Opposite channels must cancel in the center mask")

        var capped = WordLyricsAudioLoader.PCMWindowCollector(start: 0, end: nil, maxDuration: 0.0625)
        XCTAssertFalse(try capped.append(buffer))
        XCTAssertThrowsError(try capped.append(buffer)) { error in
            guard case WordLyricsAlignmentError.tooLong = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(capped.duration, 0.0625)
    }

    func testPacketResamplingAndVocalMaskMatchContinuousTrackAcrossSeams() throws {
        let rate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_093))
        let data = try XCTUnwrap(buffer.floatChannelData)
        var collector = WordLyricsAudioLoader.PCMWindowCollector(start: 0, end: nil)
        let length = 187_111
        func sample(_ i: Int) -> Float { Float(i % 107) / 107 - 0.5 }
        for base in stride(from: 0, to: length, by: 4_093) {
            let size = min(length - base, 4_093)
            buffer.frameLength = AVAudioFrameCount(size)
            for i in 0..<size {
                data[0][i] = sample(base + i)
                data[1][i] = sample(base + i) * 0.5
            }
            XCTAssertFalse(try collector.append(buffer))
        }
        let ratio = rate / 16_000
        let reference = (0..<Int(Double(length) / ratio)).map { i -> Float in
            let center = Double(i) * ratio
            var sum = 0.0, weights = 0.0
            for j in max(0, Int(center) - 3)...min(length - 1, Int(center) + 3) {
                let weight = max(0, 1 - abs(Double(j) - center) / ratio)
                sum += weight * Double(sample(j))
                weights += weight
            }
            return Float(sum / weights)
        }
        let expected = StereoVocalPreprocessor.extractVocalMono(
            left: reference, right: reference.map { $0 * 0.5 }, sampleRate: 16_000
        )
        let actual = try collector.finish()
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertLessThan(zip(actual, expected).map { abs($0 - $1) }.max() ?? .infinity, 1e-6)
    }

    func testSeparatedStemResamplesThroughPacketBoundaryAndFlushesFinalFrame() throws {
        let left = (0..<8_197).map { Float($0 % 71) / 100 }
        let data = KaraokeStemFile.encode(left: left, right: left, sampleRate: 8_000)
        let reference = try XCTUnwrap(KaraokeStemFile.decodeMono(data)).samples
        let samples = try XCTUnwrap(WordLyricsAudioLoader.decodeStem(data))
        XCTAssertEqual(samples.count, 2 * reference.count)
        XCTAssertEqual(samples[16_383], (reference[8_191] + reference[8_192]) / 2, accuracy: 1e-6)
        XCTAssertEqual(samples.last, reference.last)
    }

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

    func testSilentFramesRespectWindowOffsetsAndPreserveQuietAudio() {
        var pcm = [Float](repeating: 0, count: 32_000)
        pcm[25_600] = 0.000_001
        for classes in [3, 4] {
            let voice = Array(repeating: 1 / Float(classes), count: classes)
            var probabilities = Array(repeating: voice, count: 21).flatMap { $0 }
            BundledLyricAlignerService.applyDigitalSilence(
                samples: pcm, start: 24_000, frames: 21, probabilities: &probabilities, classes: classes
            )
            for frame in 0..<21 {
                let expected = (7...13).contains(frame) ? voice : [1] + Array(repeating: Float.zero, count: classes - 1)
                XCTAssertEqual(Array(probabilities[(frame * classes)..<((frame + 1) * classes)]), expected)
            }
        }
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
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let cue = try WordLyricsAudioLoader.decodeWithAVAudioFile(url: tempURL, start: 0.5, end: 1.25)
        XCTAssertEqual(cue.count, 12_000)
        XCTAssertThrowsError(try WordLyricsAudioLoader.decodeWithAVAudioFile(url: tempURL, start: .greatestFiniteMagnitude, end: nil))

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

        // 1b. Serious/critical thermal state must bypass Core ML and fall back transparently to DSP.
        WordLyricsAlignmentRuntimeGate.shared.setTestingThermalOverride(true)
        let thermallySkipped = await BundledLyricAlignerService.shared.predictTrack(samples: silence, sampleRate: 16_000)
        XCTAssertNil(thermallySkipped, "Core ML prediction must yield under serious/critical thermal pressure")
        let thermalFallback = await BundledLyricAlignerService.shared.analyzeVocalProfile(samples: silence, sampleRate: 16_000)
        XCTAssertFalse(thermalFallback.usedNeuralModel, "Thermal fallback must use lightweight DSP instead of Core ML")

        WordLyricsAlignmentRuntimeGate.shared.setTestingThermalOverride(false)
        let thermalRecovered = await BundledLyricAlignerService.shared.analyzeVocalProfile(samples: silence, sampleRate: 16_000)
        XCTAssertTrue(thermalRecovered.usedNeuralModel, "Neural inference must resume after thermal pressure clears")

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
        let secondPass = StreamingLyricsPrefixThrottlePolicy.SnapshotRecord(
            copiedBytes: 5 * 1024 * 1024,
            uptime: 115.0,
            isWholeFile: false,
            passCount: 2
        )
        XCTAssertFalse(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 18 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 140.0,
                previous: secondPass
            ),
            "Intermediate prefix passes are capped at two to avoid repeated full-prefix CPU inference"
        )
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: true,
                copyBytes: 18 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 140.0,
                previous: secondPass
            ),
            "Whole-file completion must still run final full-track alignment after prefix cap"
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
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 512 * 1024,
                maxBytes: maxBytes,
                nowUptime: 100.0,
                previous: nil,
                isThermalConstrained: true
            ),
            "Initial prefix snapshot remains allowed under thermal pressure"
        )
        XCTAssertFalse(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: false,
                copyBytes: 6 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 120.0,
                previous: firstPass,
                isThermalConstrained: true
            ),
            "Intermediate prefix re-alignment passes must be skipped under thermal pressure"
        )
        XCTAssertTrue(
            StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
                isWholeFile: true,
                copyBytes: 12 * 1024 * 1024,
                maxBytes: maxBytes,
                nowUptime: 120.0,
                previous: firstPass,
                isThermalConstrained: true
            ),
            "Whole-file completion still runs once download finishes even under thermal pressure"
        )
    }
}
