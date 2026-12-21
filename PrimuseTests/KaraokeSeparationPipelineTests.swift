import AVFoundation
import AudioToolbox
import CoreML
import PrimuseKit
import XCTest
@testable import Primuse

final class KaraokeModelStorageTests: XCTestCase {
    func testModelRemovalCountsBothPacksAndKeepsSeparatedSongs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harmony = KaraokeVocalModel.harmonyAssetPackID
        let legacy = KaraokeVocalModel.assetPackID
        let stem = root.appendingPathComponent("song.kvst")
        try Data([1, 2, 3]).write(to: stem)
        try Data(repeating: 0, count: 28).write(to: root.appendingPathComponent(harmony))
        try Data(repeating: 0, count: 86).write(to: root.appendingPathComponent(legacy))
        let packs = KaraokeVocalModel.LocalPacks(
            isInstalled: { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) },
            size: { Int64(try Data(contentsOf: root.appendingPathComponent($0)).count) },
            remove: { try FileManager.default.removeItem(at: root.appendingPathComponent($0)) }
        )
        let bytes = try await packs.installedBytes()
        XCTAssertEqual(bytes, 114)
        var forgotten: [String] = []
        try await packs.removeAll { forgotten.append($0) }
        XCTAssertEqual(Set(forgotten), [harmony, legacy])
        XCTAssertFalse(packs.hasInstalledPack)
        let remaining = try await packs.installedBytes()
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(try Data(contentsOf: stem), Data([1, 2, 3]))
    }

    func testModelRemovalRetriesOnlyRemainingPackAfterPartialFailure() async throws {
        let harmony = KaraokeVocalModel.harmonyAssetPackID
        let legacy = KaraokeVocalModel.assetPackID
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for id in [harmony, legacy] { try Data([1]).write(to: root.appendingPathComponent(id)) }
        let packs = KaraokeVocalModel.LocalPacks(
            isInstalled: { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) },
            size: { _ in 1 },
            remove: { id in
                if FileManager.default.fileExists(atPath: root.appendingPathComponent(legacy).path), id == harmony {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.removeItem(at: root.appendingPathComponent(id))
            }
        )
        var forgotten: [String] = []
        do {
            try await packs.removeAll { forgotten.append($0) }
            XCTFail("The harmony pack could not be removed")
        } catch CocoaError.fileWriteNoPermission {}
        XCTAssertEqual(forgotten, [legacy])
        let remaining = try await packs.installedBytes()
        XCTAssertEqual(remaining, 1)
        try await packs.removeAll { _ in }
        XCTAssertFalse(packs.hasInstalledPack)
    }
}

@MainActor
final class KaraokeSeparationPipelineTests: XCTestCase {
    func testSeparationCacheCountsAllSongsAndClearsOnlyItsDirectory() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cache = root.appendingPathComponent("KaraokeStems", isDirectory: true)
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let original = root.appendingPathComponent("original.flac")
        let model = root.appendingPathComponent("model.mil")
        try Data([1, 2]).write(to: original)
        try Data([3, 4]).write(to: model)
        for (name, bytes) in [("first.kvst", 201), ("second.kvst", 302), ("unfinished.partial", 17)] {
            try Data(repeating: 0, count: bytes).write(to: cache.appendingPathComponent(name))
        }
        XCTAssertEqual(try KaraokeSeparationService.cacheSizeBytes(in: cache), 520)
        try KaraokeSeparationService.removeCachedStems(in: cache)
        XCTAssertEqual(try KaraokeSeparationService.cacheSizeBytes(in: cache), 0)
        XCTAssertNoThrow(try KaraokeSeparationService.removeCachedStems(in: cache))
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: model), Data([3, 4]))
    }

    func testCancelledQueuedJobDoesNotEnterOrReleaseRunningSlot() async throws {
        let gate = KaraokePreparationGate()
        let active = UUID(), cancelled = UUID(), next = UUID()
        try await gate.acquire(active)
        var entered = false
        let waiting = Task {
            try await gate.acquire(cancelled)
            defer { gate.release(cancelled) }
            XCTFail("A cancelled queued song must never acquire audio")
        }
        for _ in 0..<10 { await Task.yield() }
        waiting.cancel()
        do { try await waiting.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        let following = Task {
            try await gate.acquire(next)
            defer { gate.release(next) }
            entered = true
        }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(entered)
        gate.release(active)
        try await following.value
        XCTAssertTrue(entered)
    }

    func testCancellationAtSlotHandoffDoesNotStrandFollowingJob() async throws {
        let gate = KaraokePreparationGate()
        let active = UUID(), cancelled = UUID(), next = UUID()
        try await gate.acquire(active)
        let waiting = Task {
            try await gate.acquire(cancelled)
            defer { gate.release(cancelled) }
            try Task.checkCancellation()
        }
        for _ in 0..<10 { await Task.yield() }
        waiting.cancel()
        gate.release(active)
        _ = try? await waiting.value
        try await gate.acquire(next)
        gate.release(next)
    }

    func testStreamingDecodePreservesCUEAndAllModelWindows() async throws {
        let source = try fixture(rate: 44_100, frames: 100_003)
        defer { try? FileManager.default.removeItem(at: source) }
        let prepared = try await KaraokeSeparationService.decodeModelAudioFile(
            file: KaraokeAudioFile(url: source), start: 0.25, end: 2.0
        )
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        XCTAssertEqual(prepared.frames, 77_175)
        let samples = try readAudio(prepared.url)
        let original = try readAudio(source)
        XCTAssertEqual(samples.left, Array(original.left[11_025..<88_200]))
        XCTAssertEqual(samples.right, Array(original.right[11_025..<88_200]))
        let layout = KaraokeDemucsLayout(sampleRate: 44_100, fftSize: 4096, hopLength: 1024,
                                        segmentLength: 20_000, overlap: 0.25)
        let plan = KaraokeSeparationPlan(totalLength: prepared.frames, layout: layout)
        let audioFile = try AVAudioFile(forReading: prepared.url)
        for segment in plan.segments {
            let actual = try KaraokeVocalSeparator.readWindow(from: audioFile, segment: segment,
                                                              totalLength: prepared.frames, layout: layout)
            XCTAssertEqual(actual.left, plan.window(segment, of: samples.left))
            XCTAssertEqual(actual.right, plan.window(segment, of: samples.right))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testInvalidCueTimesDoNotReachAFileSeekOrRemoveTheSource() async throws {
        let source = try fixture(rate: 44_100, frames: 44_100)
        defer { try? FileManager.default.removeItem(at: source) }
        let invalid: [(Double, Double?)] = [(.greatestFiniteMagnitude, nil), (0.25, .nan), (0.75, 0.5)]
        for (start, end) in invalid {
            do {
                let output = try await KaraokeSeparationService.decodeModelAudioFile(
                    file: KaraokeAudioFile(url: source), start: start, end: end
                )
                try? FileManager.default.removeItem(at: output.url)
                XCTFail("Invalid CUE window produced a file")
            } catch KaraokeSeparationError.unreadableAudio {}
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testStreamingResamplingMatchesContinuousConverterAcrossBoundariesAndTail() async throws {
        let source = try fixture(rate: 48_000, frames: 111_117)
        defer { try? FileManager.default.removeItem(at: source) }
        let prepared = try await KaraokeSeparationService.decodeModelAudioFile(
            file: KaraokeAudioFile(url: source), start: nil, end: nil
        )
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        let actual = try readAudio(prepared.url)
        let expected = try wholeBufferReference(source, sampleRate: 44_100)
        XCTAssertEqual(actual.left.count, expected.left.count)
        XCTAssertEqual(actual.right.count, expected.right.count)
        XCTAssertLessThan(zip(actual.left, expected.left).map { abs($0 - $1) }.max() ?? 1, 0.00001)
        XCTAssertLessThan(zip(actual.right, expected.right).map { abs($0 - $1) }.max() ?? 1, 0.00001)
    }

    func testFailedAndCancelledPreparationRemoveOnlyOwnedInputs() async throws {
        let invalid = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("invalid PCM".utf8).write(to: invalid)
        defer { try? FileManager.default.removeItem(at: invalid) }
        do {
            _ = try await KaraokeSeparationService.decodeModelAudioFile(
                file: KaraokeAudioFile(url: invalid, removeAfterDecoding: true), start: nil, end: nil
            )
            XCTFail("Invalid input must not produce a prepared file")
        } catch KaraokeSeparationError.unreadableAudio {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: invalid.path))
        let owned = try fixture(rate: 48_000, frames: 30_000)
        defer { try? FileManager.default.removeItem(at: owned) }
        let task = Task {
            try await KaraokeSeparationService.decodeModelAudioFile(
                file: KaraokeAudioFile(url: owned, removeAfterDecoding: true), start: nil, end: nil
            )
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
    }

    func testDirectStemTrackLoadMatchesSamplesAtBothGraphRates() async throws {
        let source = try fixture(rate: 44_100, frames: 31_337)
        defer { try? FileManager.default.removeItem(at: source) }
        let samples = try readAudio(source)
        let song = Song(id: UUID().uuidString, title: "Window Lantern", fileFormat: .wav,
                        filePath: source.path, sourceID: "karaoke-pipeline-test")
        let destination = KaraokeSeparationService.stemURL(for: song)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try KaraokeStemFile.encode(left: samples.left, right: samples.right, sampleRate: 44_100).write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        for rate in [44_100.0, 48_000.0] {
            let loaded = await KaraokeSeparationService.shared.loadStem(for: song, graphSampleRate: rate)
            let reference = await KaraokeSeparationService.shared.loadStemSamples(for: song, graphSampleRate: rate)
            let track = try XCTUnwrap(loaded)
            let expected = try XCTUnwrap(reference)
            XCTAssertEqual(track.frames, expected.left.count)
            for index in 0..<track.frames {
                XCTAssertEqual(Float(track.samples[index * 2]) / 32_767, expected.left[index], accuracy: 1.0 / 32_767)
                XCTAssertEqual(Float(track.samples[index * 2 + 1]) / 32_767, expected.right[index], accuracy: 1.0 / 32_767)
            }
        }
    }

    func testPartialStemTargetsLiveFramesAtBothGraphRatesAndPromotesWithoutUnlocking() async throws {
        let stride = 257_985 // 5.85 s at 44.1 kHz
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try KaraokeStemFile.Writer(url: url, sampleRate: 44_100, frames: stride * 2)
        let chunk = (0..<stride).map { index -> Float in
            let t = Double(index) / 44_100
            return Float(0.4 * sin(2 * Double.pi * (210 + 75 * t) * t))
        }
        try writer.write(left: chunk, right: chunk, at: stride)
        var live = KaraokeStemFile.InProgress(url: url)
        live.publish(stride..<(stride * 2))
        let window = try XCTUnwrap(live.window(at: stride + 1_000))
        let song = Song(id: UUID().uuidString, title: "River Steps", fileFormat: .wav,
                        filePath: url.path, sourceID: "karaoke-preview-test")
        let service = KaraokeSeparationService.shared
        let destination = KaraokeSeparationService.stemURL(for: song)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        var tracks: [KaraokeStemTrack] = []
        for rate in [44_100.0, 48_000.0] {
            let loaded = await service.loadStem(for: song, graphSampleRate: rate, preview: window)
            let track = try XCTUnwrap(loaded)
            XCTAssertEqual(track.firstFrame, Int((rate * 5.85).rounded()))
            let excerpt = track.monoExcerpt(24_000..<(24_000 + 8_192))
            let result = await KaraokeStemAlignmentResult.compute(
                track: track, live: excerpt, windowLength: excerpt.count,
                predictedIndex: track.firstFrame + 25_000, radius: 4_000
            )
            XCTAssertEqual(result?.match.stemIndex, track.firstFrame + 24_000)
            XCTAssertEqual(try XCTUnwrap(result?.gain), 1, accuracy: 0.001)
            tracks.append(track)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try writer.write(left: chunk, right: chunk, at: 0)
        try writer.finish()
        try FileManager.default.moveItem(at: url, to: destination)
        let stale = await service.loadStem(for: song, graphSampleRate: 44_100, preview: window)
        XCTAssertNil(stale)
        for track in tracks {
            let loaded = await service.loadStem(for: song, graphSampleRate: track.sampleRate)
            let full = try XCTUnwrap(loaded)
            let control = KaraokeRenderControl()
            control.installStem(track)
            let epoch = control.currentEpoch
            control.publishLock(delta: track.firstFrame + 200, epoch: epoch)
            XCTAssertEqual(control.renderStem()?.delta, 200)
            for frame in [1_024, 88_888, 204_800] {
                XCTAssertEqual(Int(full.samples[2 * (track.firstFrame + frame)]),
                               Int(track.samples[2 * frame]), accuracy: 2)
            }
            control.installStem(full, keepingAlignment: true)
            XCTAssertEqual(control.currentEpoch, epoch)
            XCTAssertEqual(control.renderStem()?.delta, track.firstFrame + 200)
            control.installStem(nil)
            XCTAssertFalse(control.isStemLocked)
        }
    }

    func testIndependentVocalAndBackingGainsInAudioUnit() throws {
        let control = KaraokeRenderControl()
        let samples = [Float](repeating: 0.25, count: 8_192)
        let track = KaraokeStemTrack(left: samples, right: samples, sampleRate: 44_100)
        defer { withExtendedLifetime(track) { control.installStem(nil) } }
        control.installStem(track)
        let unit = try KaraokeVocalReducerUnit(componentDescription: KaraokeVocalReducerUnit.componentDescription)
        unit.control = control
        try unit.allocateRenderResources()
        defer { unit.deallocateRenderResources() }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: unit.outputBusses[0].format, frameCapacity: 128))
        output.frameLength = 128
        let render = unit.internalRenderBlock
        func renderMix(_ vocal: Float, _ backing: Float) throws -> Float {
            control.reduction = 1 - vocal
            control.backingGain = backing
            var flags = AudioUnitRenderActionFlags()
            var time = AudioTimeStamp()
            for _ in 0..<2 {
                let status = render(&flags, &time, 128, 0, output.mutableAudioBufferList, nil) { _, _, frames, _, buffers in
                    for channel in UnsafeMutableAudioBufferListPointer(buffers) {
                        let samples = channel.mData!.assumingMemoryBound(to: Float.self)
                        for i in 0..<Int(frames) { samples[i] = 0.75 }
                    }
                    return noErr
                }
                XCTAssertEqual(status, noErr)
            }
            return try XCTUnwrap(output.floatChannelData)[0][64]
        }
        XCTAssertEqual(try renderMix(0, 0), 0.75, accuracy: 0.0001, "unlocked playback stays dry")
        control.publishLock(delta: 0, epoch: control.currentEpoch)
        XCTAssertEqual(try renderMix(0, 1), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try renderMix(1, 0), 0.25, accuracy: 0.0001)
        XCTAssertEqual(try renderMix(0.8, 0.2), 0.3, accuracy: 0.0001)
        XCTAssertEqual(try renderMix(0, 0), 0, accuracy: 0.0001)
        XCTAssertEqual(try renderMix(1, 1), 0.75, accuracy: 0.0001)
        control.stemScale = 0.5
        XCTAssertEqual(try renderMix(0, 1), 0.625, accuracy: 0.0001)
        control.markDiscontinuity()
        XCTAssertEqual(try renderMix(1, 0), 0.75, accuracy: 0.0001, "seek invalidates the previous vocal position")
        XCTAssertFalse(control.isStemLocked)
        control.installStem(nil)
        XCTAssertEqual(control.backingGain, 1)
    }

    func testConfiguredRealModelCompletesStreamingPipeline() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["PRIMUSE_TEST_KARAOKE_MODEL"],
              let audioPath = environment["PRIMUSE_TEST_KARAOKE_AUDIO"] else {
            throw XCTSkip("Requires an explicit local model and audio fixture")
        }
        let prepared = try await KaraokeSeparationService.decodeModelAudioFile(
            file: KaraokeAudioFile(url: URL(fileURLWithPath: audioPath)), start: nil, end: nil
        )
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("karaoke-test-\(UUID()).kvst")
        defer { try? FileManager.default.removeItem(at: output) }
        let separator = try KaraokeVocalSeparator(modelURL: URL(fileURLWithPath: modelPath))
        try await separator.separateVocals(file: prepared, outputURL: output, songID: "pipeline-test",
                                          progress: { _ in }, hold: {})
        let result = try XCTUnwrap(KaraokeStemFile.decode(Data(contentsOf: output)))
        XCTAssertEqual(result.header.frames, prepared.frames)
        XCTAssertEqual(result.header.sampleRate, 44_100)
        XCTAssertTrue(result.left.allSatisfy(\.isFinite))
        XCTAssertTrue(result.right.allSatisfy(\.isFinite))
    }

    func testHarmonyAssetPackMetadataAndStagedHarmonySeparator() async throws {
        XCTAssertEqual(KaraokeVocalModel.harmonyAssetPackID, "KaraokeHarmonyModel")
        XCTAssertEqual(KaraokeVocalModel.harmonyModelDirectory, "PrimuseKaraokeHarmony.mlmodelc")
        XCTAssertEqual(KaraokeVocalModel.assetPackID, "KaraokeVocalModel")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let stagedHarmony = repoRoot.appendingPathComponent("build/DeveloperWorkflow/models/PrimuseKaraokeHarmony/PrimuseKaraokeHarmony.mlpackage")
        guard FileManager.default.fileExists(atPath: stagedHarmony.path) else {
            throw XCTSkip("Staged PrimuseKaraokeHarmony.mlpackage not present on disk")
        }
        let separator = try KaraokeVocalSeparator(modelURL: stagedHarmony, computeUnits: .cpuOnly)
        let silence = [Float](repeating: 0, count: 22_050)
        let stem = try await separator.separateVocals(left: silence, right: silence, songID: "harmony-smoke")
        XCTAssertEqual(stem.left.count, 22_050)
        XCTAssertEqual(stem.right.count, 22_050)
        XCTAssertTrue(stem.left.allSatisfy(\.isFinite))
    }

    func testModelAudioReaderTreatsAudioFileEOFAsEndOfStream() throws {
        let source = try fixture(rate: 44_100, frames: 10_000)
        defer { try? FileManager.default.removeItem(at: source) }
        let file = try AVAudioFile(forReading: source)
        let reader = try KaraokeModelAudioReader(file: file, remaining: 15_000)
        var totalFrames = 0
        while let chunk = try reader.read(frames: 4_096) {
            totalFrames += Int(chunk.frameLength)
        }
        XCTAssertEqual(totalFrames, 10_000)
        XCTAssertNil(try reader.read(frames: 4_096))
    }

    func testModelAudioDecodesMislabeledFLACWithTrailingTagThroughLastSample() async throws {
        let frames = 100_003
        let original = try flacFixture(frames: frames)
        defer { try? FileManager.default.removeItem(at: original) }
        let reference = try readAudio(original)
        var tagged = try Data(contentsOf: original)
        tagged.append(Data("TAG".utf8))
        tagged.append(Data(repeating: 0, count: 125))
        for suffix in ["mp3", "flac", ""] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString + (suffix.isEmpty ? "" : ".\(suffix)")
            )
            try tagged.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let prepared = try await KaraokeSeparationService.decodeModelAudioFile(
                file: KaraokeAudioFile(url: url), start: nil, end: nil
            )
            defer { try? FileManager.default.removeItem(at: prepared.url) }
            let samples = try readAudio(prepared.url)
            XCTAssertEqual(prepared.frames, frames)
            XCTAssertEqual(samples.left.count, frames)
            XCTAssertEqual(samples.right.count, frames)
            XCTAssertLessThan(zip(samples.left, reference.left).map { abs($0 - $1) }.max() ?? 1, 0.00001)
            XCTAssertLessThan(zip(samples.right, reference.right).map { abs($0 - $1) }.max() ?? 1, 0.00001)
            XCTAssertEqual(try Data(contentsOf: url), tagged)
        }
    }

    func testMislabeledFLACPreservesCUESlice() async throws {
        let source = try flacFixture(frames: 100_003)
        defer { try? FileManager.default.removeItem(at: source) }
        let reference = try readAudio(source)
        let url = source.deletingPathExtension().appendingPathExtension("mp3")
        try FileManager.default.moveItem(at: source, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = try await KaraokeSeparationService.decodeForModel(
            file: KaraokeAudioFile(url: url, removeAfterDecoding: true), start: 0.25, end: 1.5
        )
        XCTAssertEqual(samples.left.count, 55_125)
        XCTAssertLessThan(zip(samples.left, reference.left[11_025..<66_150]).map { abs($0 - $1) }.max() ?? 1, 0.00001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testMislabeledWAVResamplesMonoForSeparation() async throws {
        let source = try monoWAVFixture(rate: 48_000, frames: 96_000)
        defer { try? FileManager.default.removeItem(at: source) }
        let url = source.deletingPathExtension().appendingPathExtension("mp3")
        try FileManager.default.moveItem(at: source, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = try await KaraokeSeparationService.decodeForModel(
            file: KaraokeAudioFile(url: url), start: 0.5, end: 1.5
        )
        XCTAssertEqual(samples.left.count, 44_100)
        XCTAssertEqual(samples.left, samples.right)
        XCTAssertGreaterThan(samples.left.map(abs).max() ?? 0, 0.1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testTruncatedFLACDoesNotProduceAPartialModelInput() async throws {
        let source = try flacFixture(frames: 100_003)
        defer { try? FileManager.default.removeItem(at: source) }
        let bytes = try Data(contentsOf: source)
        let url = source.deletingPathExtension().appendingPathExtension("mp3")
        try bytes.prefix(bytes.count * 2 / 3).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let partial = try await KaraokeSeparationService.decodeModelAudioFile(
                file: KaraokeAudioFile(url: url), start: nil, end: nil
            )
            defer { try? FileManager.default.removeItem(at: partial.url) }
            XCTFail("A truncated track cannot be cached as a complete stem (\(partial.frames) frames)")
        } catch KaraokeSeparationError.unreadableAudio {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    private func flacFixture(frames: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flac")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<frames {
            channels[0][i] = Float(i % 137 - 68) / 128
            channels[1][i] = Float(i % 241 - 120) / 256
        }
        try file.write(from: buffer)
        return url
    }

    /// 系统解码器打不开的格式走 FFmpeg(#584):单声道复制成两路、换到模型的采样率、只读要的那一段。
    func testFFmpegFallbackUpmixesMonoAndResamplesTheRequestedSpan() async throws {
        let source = try monoWAVFixture(rate: 48_000, frames: 96_000)
        defer { try? FileManager.default.removeItem(at: source) }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("karaoke-ffmpeg-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: destination) }
        let frames = try await KaraokeSeparationService.decodeWithFFmpeg(url: source, start: 0.5, end: 1.5, to: destination)
        XCTAssertEqual(frames, 44_100)
        let file = try AVAudioFile(forReading: destination)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        XCTAssertEqual(file.processingFormat.sampleRate, KaraokeSeparationService.modelSampleRate)
        XCTAssertEqual(Int(file.length), frames)
        let samples = try readAudio(destination)
        XCTAssertEqual(samples.left, samples.right)
        XCTAssertGreaterThan(samples.left.map(abs).max() ?? 0, 0.1)
    }

    func testDecoderFallbackNeverRetriesCancellationLimitsOrDiskFailures() {
        XCTAssertTrue(KaraokeSeparationService.canRetryDecoding(KaraokeSeparationError.unreadableAudio))
        XCTAssertTrue(KaraokeSeparationService.canRetryDecoding(NSError(domain: NSOSStatusErrorDomain, code: -50)))
        XCTAssertFalse(KaraokeSeparationService.canRetryDecoding(CancellationError()))
        XCTAssertFalse(KaraokeSeparationService.canRetryDecoding(KaraokeSeparationError.tooLong))
        XCTAssertFalse(KaraokeSeparationService.canRetryDecoding(CocoaError(.fileWriteOutOfSpace)))
    }

    func testFFmpegFallbackRejectsUnreadableInput() async throws {
        let invalid = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("not audio at all".utf8).write(to: invalid)
        defer { try? FileManager.default.removeItem(at: invalid) }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("karaoke-ffmpeg-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: destination) }
        do {
            _ = try await KaraokeSeparationService.decodeWithFFmpeg(url: invalid, start: nil, end: nil, to: destination)
            XCTFail("Unreadable input must not produce model audio")
        } catch KaraokeSeparationError.unreadableAudio {} catch { XCTFail("Unexpected error: \(error)") }
    }

    /// 提前分离只备已经在这台设备上的文件。
    func testUpcomingSeparationNeedsAFileOnThisDevice() async throws {
        let isReadableWithoutURL = await KaraokeSeparationService.isReadableWithoutDownload(nil)
        XCTAssertFalse(isReadableWithoutURL)
        let local = try fixture(rate: 44_100, frames: 4_410)
        defer { try? FileManager.default.removeItem(at: local) }
        let isReadableLocally = await KaraokeSeparationService.isReadableWithoutDownload(local)
        XCTAssertTrue(isReadableLocally)
    }

    private func monoWAVFixture(rate: Double, frames: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("karaoke-mono-\(UUID()).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames {
            buffer.floatChannelData![0][index] = Float(sin(Double(index) / rate * 2 * .pi * 440)) * 0.5
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        return url
    }

    private func fixture(rate: Double, frames: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("karaoke-fixture-\(UUID()).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames {
            let phase = Double(index) / rate
            buffer.floatChannelData![0][index] = Float(sin(phase * 2 * .pi * 437)) * 0.4
            buffer.floatChannelData![1][index] = Float(cos(phase * 2 * .pi * 773)) * 0.3
        }
        try file.write(from: buffer)
        return url
    }

    private func readAudio(_ url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))),
                Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: Int(buffer.frameLength))))
    }

    private func wholeBufferReference(_ url: URL, sampleRate: Double) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let converter = try XCTUnwrap(AVAudioConverter(from: input.format, to: format))
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
            frameCapacity: AVAudioFrameCount(ceil(Double(input.frameLength) * sampleRate / input.format.sampleRate)) + 4096))
        let pending = ReferenceInput(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let next = pending.take() else { inputStatus.pointee = .endOfStream; return nil }
            inputStatus.pointee = .haveData
            return next
        }
        XCTAssertNotEqual(status, .error)
        if let error { throw error }
        return (Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))),
                Array(UnsafeBufferPointer(start: output.floatChannelData![1], count: Int(output.frameLength))))
    }
}

private final class ReferenceInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? { defer { buffer = nil }; return buffer }
}

/// With ReplayGain on, the AI stem is subtracted at the gain the player applied in front of the remover.
@MainActor
final class KaraokeStemProgramGainTests: XCTestCase {
    /// A mask-separated stem carries leakage correlated with the accompaniment, which inflates the
    /// least-squares estimate; subtracting at the applied gain removes the lead and nothing else.
    func testReplayGainSubtractsTheAppliedGainDespiteCorrelatedLeakage() throws {
        let gain: Float = 0.5
        let leakage: Float = 0.3
        let frames = 8_000
        // 441 Hz and 1,102.5 Hz both complete whole cycles every 200 samples: the parts are orthogonal.
        let lead = (0..<frames).map { Float(0.2 * sin(2 * Double.pi * 441 * Double($0) / 44_100)) }
        let backing = (0..<frames).map { Float(0.4 * sin(2 * Double.pi * 1_102.5 * Double($0) / 44_100)) }
        let stem = zip(lead, backing).map { $0 + leakage * $1 }
        let live = zip(lead, backing).map { gain * ($0 + $1) }

        var estimator = KaraokeStemGainEstimator()
        let estimate = try XCTUnwrap(KaraokeStemAligner.gain(live: live, excerpt: stem, excerptStart: 0, stemIndex: 0))
        for _ in 0..<KaraokeStemGainEstimator.minimumCount { estimator.record(estimate) }
        XCTAssertGreaterThan(estimator.scale, Double(gain) * 1.4, "leakage in the stem inflates the estimate")

        let scale = estimator.scale(replayGainEnabled: true, exactGain: gain)
        XCTAssertEqual(scale, Double(gain), accuracy: 1e-9)
        let track = KaraokeStemTrack(left: stem, right: stem, sampleRate: 44_100)
        let output = try renderStemSubtraction(live: live, track: track, stemScale: Float(scale))
        // The first block ramps in; after it only the accompaniment the model kept remains.
        let error = (500..<frames).map { abs(output[$0] - gain * (1 - leakage) * backing[$0]) }.max() ?? 1
        XCTAssertLessThan(error, 1e-4)
    }

    func testReplayGainOffStaysUnityAndNormalPlaybackUsesThePrimaryNodeVolume() throws {
        let (player, settings) = try makePlayer(replayGain: false)
        var estimator = KaraokeStemGainEstimator()
        for _ in 0..<KaraokeStemGainEstimator.minimumCount { estimator.record(0.9) }
        player.audioEngine.applyProgramVolume(0.5)
        XCTAssertEqual(estimator.scale(appliesTo: player), 1)
        XCTAssertEqual(estimator.scale(replayGainEnabled: false, exactGain: 0.5), 1)

        settings.replayGainEnabled = true
        XCTAssertEqual(try XCTUnwrap(player.karaokeStemProgramGain), 0.5, accuracy: 1e-6)
        XCTAssertEqual(estimator.scale(appliesTo: player), 0.5, accuracy: 1e-6)

        // Mid-crossfade both nodes ramp: the applied gain is unknown and the estimate stays the fallback.
        player.isCrossfading = true
        XCTAssertNil(player.karaokeStemProgramGain)
        XCTAssertEqual(estimator.scale(appliesTo: player), 0.9, accuracy: 1e-9)
        XCTAssertEqual(KaraokeStemGainEstimator().scale(appliesTo: player), 1)
        player.isCrossfading = false
    }

    func testGaplessSuccessorCarriesItsSampleFactorAndNeverTheNodeVolumeAlone() throws {
        let (player, _) = try makePlayer(replayGain: true)
        let first = Song(id: UUID().uuidString, title: "Lantern Quay", fileFormat: .flac,
                         filePath: "/fixture/lantern-quay.flac", sourceID: "karaoke-gain-test")
        let next = Song(id: UUID().uuidString, title: "Saltglass Morning", fileFormat: .flac,
                        filePath: "/fixture/saltglass-morning.flac", sourceID: "karaoke-gain-test")
        // The chain's node plays at 0.5; the successor's own ReplayGain volume is 0.8.
        player.audioEngine.applyProgramVolume(0.5)
        let factor = try XCTUnwrap(ReplayGainPolicy.gaplessSampleScale(targetVolume: 0.8, nodeVolume: 0.5))
        let playID = UUID()
        player.playID = playID
        player.currentSong = next
        player.activeGaplessFeed = .init(playID: playID, transition: completedTransition(for: next, sampleScale: factor))
        XCTAssertEqual(try XCTUnwrap(player.karaokeStemProgramGain), 0.8, accuracy: 1e-6)
        XCTAssertEqual(KaraokeStemGainEstimator().scale(appliesTo: player), 0.8, accuracy: 1e-6)

        // Unscaled samples: the successor's gain is whatever the node carries.
        player.activeGaplessFeed = .init(playID: playID, transition: completedTransition(for: next, sampleScale: nil))
        XCTAssertEqual(try XCTUnwrap(player.karaokeStemProgramGain), 0.5, accuracy: 1e-6)

        // A successor feed that is not the audible song tells nothing: fall back to the estimate.
        player.activeGaplessFeed = .init(playID: playID, transition: completedTransition(for: first, sampleScale: factor))
        XCTAssertNil(player.karaokeStemProgramGain)

        // A seek starts a new play at the song's own node volume; the old factor no longer applies.
        player.activeGaplessFeed = .init(playID: playID, transition: completedTransition(for: next, sampleScale: factor))
        player.playID = UUID()
        player.audioEngine.applyProgramVolume(0.8)
        XCTAssertEqual(try XCTUnwrap(player.karaokeStemProgramGain), 0.8, accuracy: 1e-6)
    }

    private func makePlayer(replayGain: Bool) throws -> (AudioPlayerService, PlaybackSettingsStore) {
        let suite = "KaraokeStemProgramGain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.outputMode = .effects
        settings.replayGainEnabled = replayGain
        let player = AudioPlayerService(
            playbackSettings: settings,
            audioEngine: AudioEngine(volumeDefaults: defaults, outputDefaults: defaults),
            activateAudioSession: { _ in }
        )
        return (player, settings)
    }

    private func completedTransition(for song: Song, sampleScale: Float?) -> GaplessTransitionState {
        let ticket = PlaybackAdvanceTicket(generation: 0, itemID: song.id)
        let transition = GaplessTransitionState(queueGeneration: 0, advanceTicket: ticket)
        transition.prepared = GaplessPreparedTrack(
            queueEntryID: UUID(), song: song, url: URL(fileURLWithPath: song.filePath), decoderKind: .native,
            followingTransition: GaplessTransitionState(queueGeneration: 0, advanceTicket: ticket),
            carriesProgramGain: true, sampleScale: sampleScale, sourceSampleRate: 44_100, sampleRateHandoff: nil
        )
        return transition
    }

    func testSingAlongKeepsReducingAfterLockOnFaintLeakageAndUsesRecoveredVocals() throws {
        let span = 44_000
        let frames = span * 6
        func wave(_ period: Int, _ volume: Float) -> [Float] {
            (0..<frames).map { volume * Float(sin(2 * Double.pi * Double($0) / Double(period))) }
        }
        let lead = wave(100, 0.3), instrument = wave(40, 0.16), side = wave(20, 0.2)
        let live = (0..<frames).map { (4 * span..<5 * span).contains($0) ? instrument[$0] : lead[$0] + instrument[$0] }
        // Two weak intervals with perfect timing, two clean vocal phrases,
        // an instrumental break and a preview running out mid-phrase.
        var progress = KaraokeStemFile.InProgress(url: FileManager.default.temporaryDirectory)
        progress.publish(0..<(5 * span + span / 2))
        let preview = try XCTUnwrap(progress.window(at: 0))
        let count = preview.range.count
        let track = try KaraokeStemTrack(sampleRate: 44_100, frameCapacity: count, preview: preview) { pcm in
            for i in 0..<count {
                let voice: Float = switch i / span {
                case 0, 2: live[i] * 0.003
                case 4: 0
                default: lead[i]
                }
                pcm[2 * i] = Int16((voice * 32_767).rounded())
                pcm[2 * i + 1] = pcm[2 * i]
            }
            return count
        }
        let output = try renderStemSubtraction(live: live, track: track, stemScale: 1, side: side, singAlongLockAt: span / 2)
        func amplitude(_ period: Int, in section: Int) -> Double {
            let end = section == 5 ? count + 5_000 : (section + 1) * span
            var x = 0.0, y = 0.0
            for i in (end - 10_000)..<end {
                let angle = 2 * Double.pi * Double(i) / Double(period)
                x += Double(output[i]) * sin(angle)
                y += Double(output[i]) * cos(angle)
            }
            return hypot(x, y) / 5_000
        }
        for section in 0..<6 {
            XCTAssertLessThan(amplitude(100, in: section), 0.03, "lead in section \(section)")
            XCTAssertEqual(amplitude(20, in: section), 0.2, accuracy: 0.01)
        }
        for section in [1, 3, 4] {
            XCTAssertEqual(amplitude(40, in: section), 0.16, accuracy: 0.01, "centred backing in section \(section)")
        }
    }

    private func renderStemSubtraction(
        live: [Float], track: KaraokeStemTrack, stemScale: Float, side: [Float]? = nil, singAlongLockAt: Int? = nil
    ) throws -> [Float] {
        let control = KaraokeRenderControl()
        defer { withExtendedLifetime(track) { control.installStem(nil) } }
        control.installStem(track)
        if singAlongLockAt != nil {
            control.stemBridge = .singAlong
            control.stemFadeDuration = 0.3
        }
        control.reduction = 1
        control.stemScale = stemScale
        let unit = try KaraokeVocalReducerUnit(componentDescription: KaraokeVocalReducerUnit.componentDescription)
        unit.control = control
        try unit.allocateRenderResources()
        defer { unit.deallocateRenderResources() }
        let block = 500
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: unit.outputBusses[0].format,
                                                    frameCapacity: AVAudioFrameCount(block)))
        buffer.frameLength = AVAudioFrameCount(block)
        let render = unit.internalRenderBlock
        var output: [Float] = []
        for start in Swift.stride(from: 0, to: live.count, by: block) {
            if start == (singAlongLockAt ?? 0) { control.publishLock(delta: 0, epoch: control.currentEpoch) }
            var flags = AudioUnitRenderActionFlags()
            var time = AudioTimeStamp()
            let status = render(&flags, &time, AUAudioFrameCount(block), 0, buffer.mutableAudioBufferList, nil) { _, _, frames, _, buffers in
                for (index, channel) in UnsafeMutableAudioBufferListPointer(buffers).enumerated() {
                    let samples = channel.mData!.assumingMemoryBound(to: Float.self)
                    for i in 0..<Int(frames) {
                        let difference = side?[start + i] ?? 0
                        samples[i] = live[start + i] + (index == 0 ? difference : -difference)
                    }
                }
                return noErr
            }
            XCTAssertEqual(status, noErr)
            output.append(contentsOf: UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: block))
        }
        return output
    }
}

@MainActor
final class KaraokeRecordingTests: XCTestCase {
    func testMixdownFinishesAtEOFForPartialAndFullChunks() async throws {
        for frames in [4_096, 8_192, 20_003] {
            try await verifyMix(rate: 44_100, channels: 2, frames: frames)
            try await verifyMix(rate: 48_000, channels: 1, frames: frames)
        }
    }

    func testHighSampleRateTakesProduceReadableAAC() async throws {
        for rate in [88_200.0, 96_000, 176_400, 192_000] {
            try await verifyMix(rate: rate, channels: 2, frames: Int(rate) + 333)
        }
    }

    func testFailedMixLeavesSourceTakesReadable() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("take.caf")
        try writeTake(source, rate: 48_000, channels: 1, frames: 8_192, amplitude: 0.2)
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data([0]).write(to: blocker)
        do {
            _ = try await KaraokeMixdown.mix(
                accompaniment: .init(url: source, firstHostSeconds: 1),
                voice: .init(url: source, firstHostSeconds: 1),
                outputLatency: 0, inputLatency: 0, voiceGain: 1,
                destination: blocker.appendingPathComponent("recording.m4a")
            )
            XCTFail("An unwritable destination must fail")
        } catch {
            let retained = try AVAudioFile(forReading: source)
            XCTAssertEqual(retained.length, 8_192)
        }
    }

    func testLocalCaptureChainPreservesInputSampleRateAcrossMonitorNode() throws {
        for (rate, channels) in [(48_000.0, AVAudioChannelCount(1)), (48_000.0, 2), (96_000.0, 1)] {
            let engine = AVAudioEngine()
            let source = AVAudioPlayerNode()
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.mediumHall)
            let monitor = AVAudioMixerNode()
            engine.attach(source)
            engine.attach(reverb)
            engine.attach(monitor)
            let inputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
            try KaraokeMicrophone.connectLocalCaptureChain(
                input: source,
                reverb: reverb,
                monitor: monitor,
                inputFormat: inputFormat,
                in: engine
            )
            XCTAssertEqual(reverb.outputFormat(forBus: 0).sampleRate, rate)
            XCTAssertEqual(monitor.outputFormat(forBus: 0).sampleRate, rate)
            XCTAssertEqual(engine.mainMixerNode.inputFormat(forBus: 0).sampleRate, rate)
        }
    }

    #if os(iOS)
    func testLiveInputCaptureChainDeliversRingAndRecordingTapAtHardwareRate() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            policy: .default,
            options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]
        )
        try session.setActive(true)
        defer { try? session.setActive(false) }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw XCTSkip("No simulator audio input route available")
        }
        let reverb = AVAudioUnitReverb()
        reverb.loadFactoryPreset(.mediumHall)
        let monitor = AVAudioMixerNode()
        engine.attach(reverb)
        engine.attach(monitor)
        try KaraokeMicrophone.connectLocalCaptureChain(
            input: input,
            reverb: reverb,
            monitor: monitor,
            inputFormat: inputFormat,
            in: engine
        )
        monitor.outputVolume = 0
        engine.mainMixerNode.outputVolume = 0

        let ring = KaraokeSampleRing(capacity: 1 << 16)
        try KaraokeTap.installRing(on: input, format: inputFormat, ring: ring)
        engine.prepare()
        try engine.start()
        defer {
            _ = PrimuseRemoveNodeTap(reverb, 0)
            _ = PrimuseRemoveNodeTap(input, 0)
            engine.stop()
        }

        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let voiceURL = directory.appendingPathComponent("voice.caf")
        let reverbFormat = reverb.outputFormat(forBus: 0)
        XCTAssertEqual(reverbFormat.sampleRate, inputFormat.sampleRate)
        XCTAssertEqual(monitor.outputFormat(forBus: 0).sampleRate, inputFormat.sampleRate)

        let writer = try KaraokeTakeWriter(url: voiceURL, format: reverbFormat)
        try KaraokeTap.installWriter(on: reverb, format: reverbFormat, writer: writer)
        try await Task.sleep(for: .milliseconds(600))
        _ = PrimuseRemoveNodeTap(reverb, 0)

        let firstHost = writer.finish()
        XCTAssertGreaterThan(ring.totalWritten, 0)
        XCTAssertNotNil(firstHost)
        let voiceFile = try AVAudioFile(forReading: voiceURL)
        XCTAssertGreaterThan(voiceFile.length, 0)
    }
    #endif

    func testTakeWriterUsesFallbackHostTimeAndRejectsEmptyTake() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        let emptyWriter = try KaraokeTakeWriter(url: directory.appendingPathComponent("empty.caf"), format: format)
        let emptyBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        emptyBuffer.frameLength = 0
        emptyWriter.append(emptyBuffer, at: AVAudioTime(sampleTime: 0, atRate: 48_000))
        XCTAssertNil(emptyWriter.finish())

        let url = directory.appendingPathComponent("fallback-host.caf")
        let writer = try KaraokeTakeWriter(url: url, format: format)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256
        writer.append(buffer, at: AVAudioTime(sampleTime: 0, atRate: 48_000))
        XCTAssertNotNil(writer.finish())
        let written = try AVAudioFile(forReading: url)
        XCTAssertEqual(written.length, 256)
    }

    private func verifyMix(rate: Double, channels: AVAudioChannelCount, frames: Int) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let accompaniment = directory.appendingPathComponent("accompaniment.caf")
        let voice = directory.appendingPathComponent("voice.caf")
        let destination = directory.appendingPathComponent("recording.m4a")
        try writeTake(accompaniment, rate: rate, channels: channels, frames: frames, amplitude: 0)
        // A different microphone rate and channel count must still preserve the sung voice.
        try writeTake(voice, rate: 48_000, channels: 1,
                      frames: Int(ceil(Double(frames) / rate * 48_000)), amplitude: 0.2)
        let result = try await KaraokeMixdown.mix(
            accompaniment: .init(url: accompaniment, firstHostSeconds: 1),
            voice: .init(url: voice, firstHostSeconds: 1),
            outputLatency: 0, inputLatency: 0, voiceGain: 1, destination: destination
        )
        XCTAssertEqual(result, destination)
        let output = try AVAudioFile(forReading: result)
        let targetRate = rate == 44_100 ? 44_100.0 : 48_000.0
        XCTAssertEqual(output.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(output.processingFormat.sampleRate, targetRate)
        XCTAssertEqual(output.processingFormat.channelCount, channels)
        XCTAssertEqual(Double(output.length), Double(frames) / rate * targetRate, accuracy: 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: output.processingFormat, frameCapacity: AVAudioFrameCount(output.length)
        ))
        try output.read(into: buffer, frameCount: AVAudioFrameCount(output.length))
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        XCTAssertTrue(samples.allSatisfy(\.isFinite))
        let energy = samples.reduce(0.0) { $0 + Double($1 * $1) }
        XCTAssertGreaterThan(sqrt(energy / Double(samples.count)), 0.05)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("karaoke-recording-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeTake(_ url: URL, rate: Double, channels: AVAudioChannelCount,
                           frames: Int, amplitude: Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        defer { file.close() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(channels) {
            for frame in 0..<frames {
                buffer.floatChannelData![channel][frame] = amplitude * Float(sin(Double(frame) / rate * 2 * .pi * 437))
            }
        }
        try file.write(from: buffer)
    }
}
