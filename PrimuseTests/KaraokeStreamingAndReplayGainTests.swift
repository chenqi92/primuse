import AudioToolbox
import AVFoundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class KaraokeStreamingAndReplayGainTests: XCTestCase {
    // MARK: - 02:P0-5 Pipeline 4: Capped Stem Sample Rate + High-Rate DAC Realtime Resampling

    func testHighRateDACStemStaysNativeRateAndCancelsVocalsInAudioUnit() async throws {
        let nativeRate = 44_100.0
        let dacRate = 96_000.0
        let durationSeconds = 1.0
        let stemFrames = Int(nativeRate * durationSeconds)
        let leadAt44k = (0..<stemFrames).map { Float(0.35 * sin(2 * Double.pi * 440 * Double($0) / nativeRate)) }

        let song = Song(
            id: "high-rate-dac-\(UUID().uuidString)",
            title: "High Rate DAC",
            duration: durationSeconds,
            fileFormat: .flac,
            filePath: "/fixture/high-rate.flac",
            sourceID: "karaoke-stream-test"
        )
        let stemURL = KaraokeSeparationService.stemURL(for: song)
        try FileManager.default.createDirectory(at: stemURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try KaraokeStemFile.encode(left: leadAt44k, right: leadAt44k, sampleRate: nativeRate).write(to: stemURL)
        defer { try? FileManager.default.removeItem(at: stemURL) }

        XCTAssertEqual(KaraokeSeparationService.stemStorageSampleRate(for: 44_100), 44_100)
        XCTAssertEqual(KaraokeSeparationService.stemStorageSampleRate(for: 48_000), 48_000)
        XCTAssertEqual(KaraokeSeparationService.stemStorageSampleRate(for: 96_000), 44_100)
        XCTAssertEqual(KaraokeSeparationService.stemStorageSampleRate(for: 192_000), 44_100)

        let loaded = await KaraokeSeparationService.shared.loadStem(for: song, graphSampleRate: dacRate)
        let track = try XCTUnwrap(loaded)
        XCTAssertEqual(track.sampleRate, nativeRate, "96 kHz graph must keep stem at native 44.1 kHz without full-track upsampling")
        XCTAssertEqual(track.graphSampleRate, dacRate)
        XCTAssertEqual(track.frames, stemFrames)
        XCTAssertTrue(track.matches(graphSampleRate: dacRate))

        // Render a 96 kHz mix of lead (440 Hz) + backing (1320 Hz) through KaraokeVocalReducerUnit
        // with the native 44.1 kHz stem installed and verify clean vocal subtraction.
        let control = KaraokeRenderControl()
        defer { withExtendedLifetime(track) { control.installStem(nil) } }
        control.installStem(track)
        control.reduction = 1
        control.stemScale = 1
        control.publishLock(delta: 0, epoch: control.currentEpoch)

        let unit = try KaraokeVocalReducerUnit(componentDescription: KaraokeVocalReducerUnit.componentDescription)
        unit.control = control
        let dacFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: dacRate, channels: 2))
        try unit.inputBusses[0].setFormat(dacFormat)
        try unit.outputBusses[0].setFormat(dacFormat)
        try unit.allocateRenderResources()
        defer { unit.deallocateRenderResources() }

        let totalDacFrames = 24_000
        let block = 1_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: dacFormat, frameCapacity: AVAudioFrameCount(block)))
        buffer.frameLength = AVAudioFrameCount(block)
        let render = unit.internalRenderBlock
        var output: [Float] = []
        output.reserveCapacity(totalDacFrames)
        for start in Swift.stride(from: 0, to: totalDacFrames, by: block) {
            var flags = AudioUnitRenderActionFlags()
            var time = AudioTimeStamp()
            let status = render(&flags, &time, AUAudioFrameCount(block), 0, buffer.mutableAudioBufferList, nil) { _, _, frames, _, buffers in
                for channel in UnsafeMutableAudioBufferListPointer(buffers) {
                    let samples = channel.mData!.assumingMemoryBound(to: Float.self)
                    for i in 0..<Int(frames) {
                        let t = Double(start + i) / dacRate
                        let lead = Float(0.35 * sin(2 * Double.pi * 440 * t))
                        let backing = Float(0.20 * sin(2 * Double.pi * 1_320 * t))
                        samples[i] = lead + backing
                    }
                }
                return noErr
            }
            XCTAssertEqual(status, noErr)
            output.append(contentsOf: UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: block))
        }

        // After the initial ramp block, the 440 Hz lead must be cancelled while 1320 Hz backing remains intact.
        func toneAmplitude(_ hz: Double) -> Double {
            let start = 4_000
            let count = totalDacFrames - start
            var s = 0.0, c = 0.0
            for i in start..<totalDacFrames {
                let angle = 2 * Double.pi * hz * Double(i) / dacRate
                s += Double(output[i]) * sin(angle)
                c += Double(output[i]) * cos(angle)
            }
            return 2 * hypot(s, c) / Double(count)
        }
        XCTAssertLessThan(toneAmplitude(440), 0.01, "440 Hz vocal must be cancelled on 96 kHz graph")
        XCTAssertEqual(toneAmplitude(1_320), 0.20, accuracy: 0.01, "1320 Hz backing must stay intact")

        // Verify high-rate alignment downsamples the small live window to match the native 44.1 kHz stem.
        let targetWindow = 8_192
        let liveWindow = Int((Double(targetWindow) * dacRate / nativeRate).rounded())
        let offsetInDacFrames = 24_000 // 0.25s into the track
        let liveAt96k = (0..<liveWindow).map { i -> Float in
            let t = Double(offsetInDacFrames + i) / dacRate
            return Float(0.35 * sin(2 * Double.pi * (220 + 180 * t) * t))
        }
        let sweepStem = (0..<stemFrames).map { i -> Float in
            let t = Double(i) / nativeRate
            return Float(0.35 * sin(2 * Double.pi * (220 + 180 * t) * t))
        }
        let sweepTrack = KaraokeStemTrack(left: sweepStem, right: sweepStem, sampleRate: nativeRate, graphSampleRate: dacRate)
        let aligned = await KaraokeStemAlignmentResult.compute(
            track: sweepTrack,
            live: liveAt96k,
            liveSampleRate: dacRate,
            windowLength: targetWindow,
            predictedIndex: Int(0.25 * nativeRate) + 400,
            radius: 2_000
        )
        let match = try XCTUnwrap(aligned)
        XCTAssertGreaterThan(match.match.confidence, 0.9)
        XCTAssertEqual(match.match.stemIndex, Int(0.25 * nativeRate), accuracy: 8)
    }

    // MARK: - 02:P0-5 Pipeline 2: Chunked Streaming Stem Export

    func testStreamingStemExporterMatchesChunkedSubtractionForVocalsAndInstrumental() async throws {
        let rate = 44_100.0
        let frames = 25_003 // Spans >3 chunks of 8,192 frames
        let leadL = (0..<frames).map { Float(0.35 * sin(2 * Double.pi * 440 * Double($0) / rate)) }
        let leadR = (0..<frames).map { Float(0.30 * cos(2 * Double.pi * 550 * Double($0) / rate)) }
        let backL = (0..<frames).map { Float(0.25 * sin(2 * Double.pi * 880 * Double($0) / rate)) }
        let backR = (0..<frames).map { Float(0.20 * cos(2 * Double.pi * 660 * Double($0) / rate)) }
        let mixL = zip(leadL, backL).map(+)
        let mixR = zip(leadR, backR).map(+)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stem-export-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stemURL = directory.appendingPathComponent("vocal.kvst")
        try KaraokeStemFile.encode(left: leadL, right: leadR, sampleRate: rate).write(to: stemURL)

        let mixURL = directory.appendingPathComponent("mix.caf")
        try writeStereoCAF(to: mixURL, rate: rate, left: mixL, right: mixR)

        let vocalsWAV = try KaraokeStemExporter.streamExport(
            stemURL: stemURL,
            mixURL: nil,
            sampleRate: rate,
            format: .wav,
            fileName: "vocals.wav"
        )
        defer { try? FileManager.default.removeItem(at: vocalsWAV.deletingLastPathComponent()) }
        let exportedVocals = try readStereo(vocalsWAV)
        XCTAssertEqual(exportedVocals.left.count, frames)
        for i in stride(from: 0, to: frames, by: 97) {
            XCTAssertEqual(exportedVocals.left[i], leadL[i], accuracy: 2.0 / 32_767)
            XCTAssertEqual(exportedVocals.right[i], leadR[i], accuracy: 2.0 / 32_767)
        }

        let instrumentalWAV = try KaraokeStemExporter.streamExport(
            stemURL: stemURL,
            mixURL: mixURL,
            sampleRate: rate,
            format: .wav,
            fileName: "instrumental.wav"
        )
        defer { try? FileManager.default.removeItem(at: instrumentalWAV.deletingLastPathComponent()) }
        let exportedInstrumental = try readStereo(instrumentalWAV)
        XCTAssertEqual(exportedInstrumental.left.count, frames)
        for i in stride(from: 0, to: frames, by: 97) {
            XCTAssertEqual(exportedInstrumental.left[i], backL[i], accuracy: 2.0 / 32_767)
            XCTAssertEqual(exportedInstrumental.right[i], backR[i], accuracy: 2.0 / 32_767)
        }

        let instrumentalM4A = try KaraokeStemExporter.streamExport(
            stemURL: stemURL,
            mixURL: mixURL,
            sampleRate: rate,
            format: .m4a,
            fileName: "instrumental.m4a"
        )
        defer { try? FileManager.default.removeItem(at: instrumentalM4A.deletingLastPathComponent()) }
        let m4aFile = try AVAudioFile(forReading: instrumentalM4A)
        XCTAssertGreaterThan(m4aFile.length, AVAudioFramePosition(frames - 1_024))
    }

    // MARK: - 02:P0-5 Pipeline 3: Streaming KaraokeMixdown Alignment & Multi-Call Converter

    func testStreamingMixdownPreservesPositiveZeroAndNegativeLeadAcrossChunks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mixdown-stream-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let accRate = 48_000.0
        let accFrames = 36_000 // 0.75s (> 4 chunks of 8,192)
        let voiceRate = 44_100.0
        let voiceFrames = 33_075 // 0.75s (forces multi-chunk resampling 44.1 -> 48 kHz)

        let accURL = directory.appendingPathComponent("acc.caf")
        try writeStereoCAF(
            to: accURL,
            rate: accRate,
            left: [Float](repeating: 0, count: accFrames),
            right: [Float](repeating: 0, count: accFrames)
        )
        let voiceURL = directory.appendingPathComponent("voice.caf")
        let voiceTone = (0..<voiceFrames).map { Float(0.4 * sin(2 * Double.pi * 520 * Double($0) / voiceRate)) }
        try writeMonoCAF(to: voiceURL, rate: voiceRate, samples: voiceTone)

        // 1) Negative lead (microphone started 0.25s AFTER accompaniment -> first 12,000 frames must stay silent).
        let delayedOut = directory.appendingPathComponent("delayed.m4a")
        _ = try await KaraokeMixdown.mix(
            accompaniment: .init(url: accURL, firstHostSeconds: 10.0),
            voice: .init(url: voiceURL, firstHostSeconds: 10.25),
            outputLatency: 0,
            inputLatency: 0,
            voiceGain: 1,
            destination: delayedOut
        )
        let delayedSamples = try readStereo(delayedOut).left
        XCTAssertEqual(delayedSamples.count, accFrames, accuracy: 2_048)
        XCTAssertLessThan(rms(delayedSamples[1_000..<10_000]), 0.01, "Delayed voice must be silent before 0.25s")
        XCTAssertGreaterThan(rms(delayedSamples[14_000..<30_000]), 0.15, "Delayed voice must appear after 0.25s")

        // 2) Positive lead (microphone started 0.25s BEFORE accompaniment -> skips 0.25s, audible from start, silent at tail).
        let earlyOut = directory.appendingPathComponent("early.m4a")
        _ = try await KaraokeMixdown.mix(
            accompaniment: .init(url: accURL, firstHostSeconds: 10.25),
            voice: .init(url: voiceURL, firstHostSeconds: 10.0),
            outputLatency: 0,
            inputLatency: 0,
            voiceGain: 1,
            destination: earlyOut
        )
        let earlySamples = try readStereo(earlyOut).left
        XCTAssertGreaterThan(rms(earlySamples[2_000..<18_000]), 0.15, "Early voice must be audible right from t=0")
        XCTAssertLessThan(rms(earlySamples[26_000..<min(earlySamples.count, 35_000)]), 0.02, "Early voice must finish 0.25s early")

        // 3) Zero lead -> audible all the way through the tail (no one-shot converter tail truncation!).
        let alignedOut = directory.appendingPathComponent("aligned.m4a")
        _ = try await KaraokeMixdown.mix(
            accompaniment: .init(url: accURL, firstHostSeconds: 10.0),
            voice: .init(url: voiceURL, firstHostSeconds: 10.0),
            outputLatency: 0,
            inputLatency: 0,
            voiceGain: 1,
            destination: alignedOut
        )
        let alignedSamples = try readStereo(alignedOut).left
        XCTAssertGreaterThan(rms(alignedSamples[28_000..<min(alignedSamples.count, 34_000)]), 0.15, "Aligned voice must reach tail without truncation")
    }

    // MARK: - 02:P0-6: ReplayGain CUE Start-Time Seeking & Subtrack Accuracy

    func testReplayGainFileAnalyzerSeeksToCUEStartTimeAcrossWAVAndFLAC() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rg-cue-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wavURL = directory.appendingPathComponent("cue-album.wav")
        try writeThreeTrackFixture(to: wavURL, flac: false)
        let flacURL = directory.appendingPathComponent("cue-album.flac")
        try writeThreeTrackFixture(to: flacURL, flac: true)

        for (url, format) in [(wavURL, AudioFormat.wav), (flacURL, AudioFormat.flac)] {
            // Track 2: 2s..4s has amplitude 0.50 (track 1 at 0s..2s is 0.02 -> ~28 dB quieter!).
            var track2 = Song(
                id: "cue-track-2-\(format.rawValue)",
                title: "Track 2",
                duration: 2,
                fileFormat: format,
                filePath: url.path,
                sourceID: "rg-cue-test",
                cueStartTime: 2,
                cueEndTime: 4
            )
            let m2 = try await ReplayGainFileAnalyzer.analyze(url: url, song: track2)
            XCTAssertEqual(m2.duration, 2.0, accuracy: 0.05, "\(format) track 2 duration")
            XCTAssertEqual(m2.peak, 0.50, accuracy: 0.005, "\(format) track 2 peak must reflect 2s..4s, not track 1")
            XCTAssertEqual(try XCTUnwrap(m2.integratedLUFS), -6.02, accuracy: 0.25, "\(format) track 2 LUFS")

            // Track 3: 4s..EOF (cueEndTime == nil) has amplitude 0.10.
            track2.cueStartTime = 4
            track2.cueEndTime = nil
            let m3 = try await ReplayGainFileAnalyzer.analyze(url: url, song: track2)
            XCTAssertEqual(m3.duration, 2.0, accuracy: 0.05, "\(format) track 3 duration")
            XCTAssertEqual(m3.peak, 0.10, accuracy: 0.005, "\(format) track 3 peak must reflect 4s..6s")
            XCTAssertEqual(try XCTUnwrap(m3.integratedLUFS), -20.0, accuracy: 0.25, "\(format) track 3 LUFS")
        }
    }

    func testSongScriptFileAnalyzerRunsPooledFFmpegLoopAcrossWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ss-pool-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("windowed.flac")
        try writeThreeTrackFixture(to: url, flac: true)
        let window = SongScriptAnalysisPolicy.Window(fileStart: 2.0, fileEnd: 4.0, songOrigin: 2.0)
        let report = try await SongScriptFileAnalyzer.analyze(
            url: url,
            window: window,
            budget: SongScriptWorkBudget(dutyCycle: 1),
            tagsSound: false
        )
        XCTAssertEqual(report.analyzedSeconds, 2.0, accuracy: 0.15)
    }

    // MARK: - Helpers

    private func writeThreeTrackFixture(to url: URL, flac: Bool) throws {
        let rate = 48_000.0
        let seconds = 6
        let totalFrames = Int(rate) * seconds
        let settings: [String: Any] = flac
            ? [
                AVFormatIDKey: kAudioFormatFLAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
            ]
            : [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            defer { file.close() }
            let chunk = 48_000
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)))
            for second in 0..<seconds {
                let amplitude: Double = switch second {
                case 0..<2: 0.02
                case 2..<4: 0.50
                default: 0.10
                }
                buffer.frameLength = AVAudioFrameCount(chunk)
                let left = try XCTUnwrap(buffer.floatChannelData)[0]
                let right = try XCTUnwrap(buffer.floatChannelData)[1]
                for i in 0..<chunk {
                    let sample = Float(amplitude * sin(2 * Double.pi * 1_000 * Double(second * chunk + i) / rate))
                    left[i] = sample
                    right[i] = sample
                }
                try file.write(from: buffer)
            }
        }
        let written = try AVAudioFile(forReading: url)
        XCTAssertEqual(Int(written.length), totalFrames)
    }

    private func writeStereoCAF(to url: URL, rate: Double, left: [Float], right: [Float]) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        defer { file.close() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        buffer.frameLength = AVAudioFrameCount(left.count)
        left.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: left.count) }
        right.withUnsafeBufferPointer { buffer.floatChannelData![1].update(from: $0.baseAddress!, count: right.count) }
        try file.write(from: buffer)
    }

    private func writeMonoCAF(to url: URL, rate: Double, samples: [Float]) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        defer { file.close() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    private func readStereo(_ url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let count = Int(buffer.frameLength)
        let left = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
        let right = file.processingFormat.channelCount >= 2
            ? Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count))
            : left
        return (left, right)
    }

    private func rms(_ slice: ArraySlice<Float>) -> Double {
        guard !slice.isEmpty else { return 0 }
        let sum = slice.reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(sum / Double(slice.count))
    }
}
