import AVFoundation
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class HighFidelityDirectProcessingTests: XCTestCase {
    private func makeOfflineEngine(defaults: UserDefaults, onStart: @escaping () -> Void = {}) -> AudioEngine {
        AudioEngine(
            volumeDefaults: defaults,
            outputDefaults: defaults,
            startGraph: { graph in
                try graph.start()
                onStart()
            },
            connectDirectOutput: { graph, source, format in
                // The offline sink uses Float32 for the packed 24-bit carrier at its original rate and channel count.
                let sinkFormat = format.commonFormat == .otherFormat
                    ? try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channelCount))
                    : format
                try graph.enableManualRenderingMode(.offline, format: sinkFormat, maximumFrameCount: 4096)
                try AudioEngine.connect(source, to: graph.outputNode, format: sinkFormat, in: graph)
            }
        )
    }

    func testOutputRateDiagnosticsSeparateSourceAndGraphWithoutIdentifyingTrack() throws {
        let suite = "rate-log-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let engine = makeOfflineEngine(defaults: defaults)
        defer { engine.stop() }
        let player = AudioPlayerService(playbackSettings: settings, audioEngine: engine, activateAudioSession: { _ in })
        player.currentSong = Song(
            id: "private-id", title: "private-title", duration: 1, fileFormat: .flac,
            filePath: "/private-file.flac", sourceID: "private-source", sampleRate: 48_000, bitDepth: 24
        )
        let playID = UUID()
        player.playID = playID
        settings.matchOutputSampleRate = true
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        engine.outputFormat = format
        let line = FileLogger.redactSensitiveData(player.outputRateDiagnostic)
        XCTAssertTrue(line.contains("play=\(playID.uuidString.prefix(8))"))
        XCTAssertTrue(line.contains("sourceHz=48000"))
        XCTAssertTrue(line.contains("graphHz=44100"))
        XCTAssertTrue(line.contains("matchSetting=true matchEnabled=true"))
        XCTAssertFalse(line.contains("private-"))

        settings.matchOutputSampleRate = false
        XCTAssertTrue(player.outputRateDiagnostic.contains("matchEnabled=false"))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format, isDSDCarrier: false)
        XCTAssertTrue(player.outputRateDiagnostic.contains("matchSetting=false matchEnabled=true"))

        player.currentSong?.sampleRate = 96_000
        player.activeTranscodePlan = .transcode(bitRateKbps: 128, format: .opus)
        XCTAssertTrue(player.outputRateDiagnostic.contains("catalogHz=96000 sourceHz=48000 transcoded=true"))
        player.activeTranscodePlan = .transcode(bitRateKbps: 128, format: .mp3)
        XCTAssertTrue(player.outputRateDiagnostic.contains("sourceHz=0 transcoded=true"))
    }

    func testEnablingEQWhileRouteRecoveryWaitsForAudioReconnectsDirectProcessor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hifi-eq-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeConstantFloatWAV(to: directory.appendingPathComponent("Track.wav"), frames: 96_000)
        let source = MusicSource(id: UUID().uuidString, name: "Local", type: .local, basePath: directory.path)
        let local = LocalFileSource(sourceID: source.id, basePath: directory)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let suite = "hifi-eq-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .highFidelity
        settings.highFidelityDirectDSPOptIn = true
        settings.replayGainEnabled = false
        let keys = ["eq.enabled", "eq.bands", "eq.customBands", "eq.presetId", EQPresetLibrary.storageKey]
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }

        weak var owner: AudioPlayerService?
        var starts = 0
        let engine = makeOfflineEngine(defaults: defaults) {
            starts += 1
            guard starts == 1, let player = owner else { return }
            XCTAssertTrue(player.isLoading)
            XCTAssertNil(player.audioEngine.eqNode)
            player.equalizerService.selectFromMenu(EQPreset.bass.id)
        }
        let player = AudioPlayerService(
            sourceManager: manager, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            audioEngine: engine, activateAudioSession: { _ in }
        )
        owner = player
        defer {
            player.stopTimeUpdater()
            player.seekTask?.cancel()
            player.decodingTask?.cancel()
            engine.stop()
        }
        player.equalizerService.setEnabled(false)
        player.currentSong = Song(id: UUID().uuidString, title: "Track", duration: 2, fileFormat: .wav,
                                  filePath: "/Track.wav", sourceID: source.id, sampleRate: 0, bitDepth: 32)
        player.duration = 2
        player.registerPlayIntent()
        engine.requireGraphRebuild()
        player.seek(to: 0.25, startPlaying: true, isRecovery: true, isConfigurationRecovery: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while (engine.eqNode == nil || player.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(player.equalizerService.currentPreset.id, EQPreset.bass.id)
        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let eq = try XCTUnwrap(engine.eqNode)
        XCTAssertTrue(graph.inputConnectionPoint(for: graph.outputNode, inputBus: 0)?.node === eq)
    }

    private func writeConstantFloatWAV(
        to url: URL,
        sampleRate: Double = 48_000,
        channels: Int = 2,
        frames: Int = 4096,
        amplitude: Float = 0.5
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let layoutTag: AudioChannelLayoutTag = channels == 2
            ? kAudioChannelLayoutTag_Stereo
            : (kAudioChannelLayoutTag_Unknown | UInt32(channels))
        let layout = AVAudioChannelLayout(layoutTag: layoutTag)!
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<channels {
            for frame in 0..<frames {
                channelData[ch][frame] = amplitude
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    /// 主线程上的调用方经主线程外探测拿到的 DSD 输出格式与同步探测一致;非 DSD 返回 nil,远程地址照旧报错。
    func testOffMainDSDProbeMatchesTheSynchronousProbeAndKeepsItsErrors() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dsf = directory.appendingPathComponent("Probe.dsf")
        try writeDSF64Fixture(to: dsf)
        let decoder = NativeAudioDecoder()

        for mode in [DSDPlaybackMode.dop, .pcm] {
            let expected = try XCTUnwrap(decoder.dsdOutputFormat(for: dsf, mode: mode))
            let probed = try await decoder.dsdOutputFormatOffMain(for: dsf, mode: mode)
            XCTAssertEqual(probed, expected, "\(mode)")
        }
        let notDSD = try await decoder.dsdOutputFormatOffMain(for: directory.appendingPathComponent("Track.flac"), mode: .pcm)
        XCTAssertNil(notDSD)

        let remote = try XCTUnwrap(URL(string: "https://example.invalid/Probe.dsf"))
        do {
            _ = try await decoder.dsdOutputFormatOffMain(for: remote, mode: .dop)
            XCTFail("a remote URL must not reach SFBAudioEngine")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .unsupportedURL)
        }
    }

    private func writeDSF64Fixture(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let blockSize = 4096
        let blockCount = 3
        let bytesPerChannel = blockSize * blockCount
        let payloadSize = bytesPerChannel * 2
        var dsf = Data("DSD ".utf8)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { dsf.append(contentsOf: $0) }
        }
        appendLE(UInt64(28))
        appendLE(UInt64(92 + payloadSize))
        appendLE(UInt64(0))
        dsf.append(contentsOf: "fmt ".utf8)
        appendLE(UInt64(52))
        for field: UInt32 in [1, 0, 2, 2, 2_822_400, 8] { appendLE(field) }
        appendLE(UInt64(bytesPerChannel * 8))
        appendLE(UInt32(blockSize))
        appendLE(UInt32(0))
        dsf.append(contentsOf: "data".utf8)
        appendLE(UInt64(12 + payloadSize))
        dsf.append(Data(repeating: 0x69, count: payloadSize))
        try dsf.write(to: url)
    }

    func testMixerFreePlayerNodeVolumeDoesNotScaleOutputAndTransportFadeSkipsDeadDelay() throws {
        func measureMixerFreePeak(playerVolume: Float) throws -> Float {
            let graph = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            graph.attach(player)
            try AudioEngine.connect(player, to: graph.outputNode, format: format, in: graph)
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            try graph.start()
            defer { graph.stop() }

            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            input.frameLength = 1024
            let ptr = try XCTUnwrap(input.floatChannelData)
            for ch in 0..<2 {
                for i in 0..<1024 { ptr[ch][i] = 0.5 }
            }
            player.volume = playerVolume
            player.scheduleBuffer(input, at: nil, options: [])
            XCTAssertTrue(PrimuseStartPlayerNode(player))

            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            XCTAssertEqual(try graph.renderOffline(1024, to: output), .success)
            let outData = try XCTUnwrap(output.floatChannelData)
            var peak: Float = 0
            for i in 0..<Int(output.frameLength) { peak = max(peak, abs(outData[0][i])) }
            return peak
        }

        // Empirical proof: AVAudioPlayerNode.volume is ignored on mixer-free direct graphs.
        XCTAssertEqual(try measureMixerFreePeak(playerVolume: 1.0), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try measureMixerFreePeak(playerVolume: 0.25), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try measureMixerFreePeak(playerVolume: 0.0), 0.5, accuracy: 0.0001)

        let suite = "hifi-fade-policy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = makeOfflineEngine(defaults: defaults)
        engine.hardwareSupportsDoPCarrierOverride = { _ in true }
        defer { engine.stop() }

        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: pcmFormat, isDSDCarrier: false, includeDirectProcessor: false)
        XCTAssertFalse(engine.supportsTransportGainFade, "Plain High-Fidelity Direct must skip dead fade delay")

        try engine.configure(outputMode: .highFidelity, directSourceFormat: pcmFormat, isDSDCarrier: false, includeDirectProcessor: true)
        XCTAssertTrue(engine.supportsTransportGainFade, "Direct processor mailbox supports real pause/resume gain fades")

        let dopFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: dopFormat, isDSDCarrier: true, includeDirectProcessor: false)
        XCTAssertFalse(engine.supportsTransportGainFade, "DoP carriers must never ramp gain")
    }

    func testDirectToneFilterFollowsReplayGainAndBothBypassDoP() throws {
        let suite = "direct-tone-gain-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = makeOfflineEngine(defaults: defaults)
        defer { engine.stop() }
        engine.updateDirectTrebleRollOff(.warm)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format, isDSDCarrier: false, includeDirectProcessor: true)
        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let eq = try XCTUnwrap(engine.eqNode)
        let tone = try XCTUnwrap(engine.directToneNode)
        XCTAssertTrue(graph.inputConnectionPoint(for: tone, inputBus: 0)?.node === eq)
        XCTAssertTrue(graph.inputConnectionPoint(for: graph.outputNode, inputBus: 0)?.node === tone)

        let carrier = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: carrier, isDSDCarrier: true, includeDirectProcessor: true)
        XCTAssertNil(engine.eqNode)
        XCTAssertNil(engine.directToneNode)
        XCTAssertEqual(engine.primaryProgramVolume, 1)
    }

    func testExistingInstallRolloutPreservesBitPerfectAndHighFidelityScopedExclusiveUntilOptIn() throws {
        // 1. Fresh install: both opt-ins default to true.
        let freshSuite = "hifi-fresh-\(UUID().uuidString)"
        let freshDefaults = try XCTUnwrap(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let freshSettings = PlaybackSettingsStore(
            defaults: freshDefaults,
            cloudSync: CloudKVSSync(store: nil, defaults: freshDefaults, observing: nil)
        )
        XCTAssertTrue(freshSettings.highFidelityDirectDSPOptIn)
        XCTAssertTrue(freshSettings.exclusiveOutputInEffectsOptIn)

        // 2. Existing install upgrading from main with High-Fidelity + ReplayGain + Exclusive enabled:
        //    must stay bit-perfect and keep Exclusive scoped to High-Fidelity until explicitly opted in.
        let legacySuite = "hifi-legacy-\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let legacyPayload = PlaybackSettings(
            outputMode: .highFidelity,
            replayGainEnabled: true,
            exclusiveOutputEnabled: true,
            highFidelityDirectDSPOptIn: true,
            exclusiveOutputInEffectsOptIn: true
        )
        legacyPayload.save(defaults: legacyDefaults)
        // Ensure rollout key is absent (simulating pre-update defaults).
        legacyDefaults.removeObject(forKey: PlaybackSettings.highFidelityDecouplingRolloutKey)

        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("hifi-rollout-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let upgraded = PlaybackSettingsStore(
            defaults: legacyDefaults,
            cloudSync: CloudKVSSync(store: nil, defaults: legacyDefaults, observing: nil)
        )
        XCTAssertFalse(upgraded.highFidelityDirectDSPOptIn)
        XCTAssertFalse(upgraded.exclusiveOutputInEffectsOptIn)

        let engine = makeOfflineEngine(defaults: legacyDefaults)
        defer { engine.stop() }
        let player = AudioPlayerService(
            playbackSettings: upgraded,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine,
            activateAudioSession: { _ in }
        )
        player.equalizerService.isEnabled = true

        XCTAssertFalse(player.shouldIncludeDirectProcessor(graphMode: .highFidelity, settings: upgraded.snapshot()))
        XCTAssertFalse(player.shouldApplyReplayGain(upgraded.snapshot(), isDSDCarrier: false, directProcessorFormatUnsupported: false))
        XCTAssertTrue(player.isEqualizerBypassedByOutput)
        XCTAssertEqual(player.directProcessingBypassReason, .pendingHighFidelityOptIn)
        XCTAssertTrue(player.needsHighFidelityDirectDSPOptIn)
        XCTAssertFalse(player.equalizerService.calibrationAvailable)

        // Exclusive remains active for High-Fidelity, but inactive for Effects until confirmed.
        XCTAssertTrue(player.effectiveExclusiveOutputRequested(upgraded.snapshot(), graphMode: .highFidelity))
        XCTAssertFalse(player.effectiveExclusiveOutputRequested(upgraded.snapshot(), graphMode: .effects))

        // Confirm High-Fidelity 64-bit DSP opt-in.
        upgraded.confirmHighFidelityDirectDSP()
        XCTAssertTrue(player.shouldIncludeDirectProcessor(graphMode: .highFidelity, settings: upgraded.snapshot()))
        XCTAssertTrue(player.shouldApplyReplayGain(upgraded.snapshot(), isDSDCarrier: false, directProcessorFormatUnsupported: false))
        XCTAssertFalse(player.isEqualizerBypassedByOutput)
        XCTAssertNil(player.directProcessingBypassReason)
        XCTAssertFalse(player.needsHighFidelityDirectDSPOptIn)

        // Switch to Effects while Exclusive was previously checked: still gated until confirmed.
        upgraded.outputMode = .effects
        XCTAssertFalse(player.effectiveExclusiveOutputRequested(upgraded.snapshot(), graphMode: .effects))
        #if os(macOS)
        XCTAssertTrue(player.needsExclusiveOutputInEffectsOptIn)
        #endif
        upgraded.confirmExclusiveOutputInEffects()
        XCTAssertTrue(player.effectiveExclusiveOutputRequested(upgraded.snapshot(), graphMode: .effects))
        XCTAssertFalse(player.needsExclusiveOutputInEffectsOptIn)
    }

    func testRealPipelineDoPToPCMAndPCMToDoPHandOffAndUnsupportedFormatGaplessBypass() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("hifi-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pcmURL = tempDir.appendingPathComponent("TrackPCM.wav")
        let dsfURL = tempDir.appendingPathComponent("TrackDSD.dsf")
        let multiAURL = tempDir.appendingPathComponent("Multi10A.wav")
        let multiBURL = tempDir.appendingPathComponent("Multi10B.wav")
        try writeConstantFloatWAV(to: pcmURL, sampleRate: 48_000, channels: 2, frames: 4096, amplitude: 0.5)
        try writeDSF64Fixture(to: dsfURL)

        let sourceID = "local-hifi-\(UUID().uuidString)"
        let source = MusicSource(id: sourceID, name: "HiFi Test", type: .local, basePath: tempDir.path)
        let local = LocalFileSource(sourceID: sourceID, basePath: tempDir)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })

        var pcmSong = Song(
            id: "pcm-\(UUID())", title: "PCM Track", duration: 1, fileFormat: .wav,
            filePath: "/TrackPCM.wav", sourceID: sourceID, sampleRate: 48_000, bitDepth: 32
        )
        pcmSong.replayGainTrackGain = -6
        var dsdSong = Song(
            id: "dsd-\(UUID())", title: "DSD Track", duration: 1, fileFormat: .dsf,
            filePath: "/TrackDSD.dsf", sourceID: sourceID, sampleRate: 2_822_400, bitDepth: 1
        )
        dsdSong.replayGainTrackGain = -6

        let suite = "hifi-handoff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .highFidelity
        settings.dsdPlaybackMode = .automatic
        settings.gaplessEnabled = true
        settings.replayGainEnabled = true
        settings.replayGainMode = .track

        let engine = makeOfflineEngine(defaults: defaults)
        engine.hardwareSupportsDoPCarrierOverride = { _ in true }
        defer { engine.stop() }
        let player = AudioPlayerService(
            sourceManager: manager,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: tempDir.appendingPathComponent("session.json")),
            audioEngine: engine,
            activateAudioSession: { _ in }
        )

        // 1. DoP -> PCM hand-off through real transition planning & output pipeline configuration.
        let dopFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: dopFormat, isDSDCarrier: true)
        player.setQueue([dsdSong, pcmSong], startAt: 0)
        player.currentSong = dsdSong
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings.snapshot()), .restart)

        let pcmPlayID = UUID()
        player.playID = pcmPlayID
        let pcmMode = try await player.configureOutputPipeline(
            for: pcmSong, url: pcmURL, expectedPlayID: pcmPlayID, forceDSDToPCM: false
        )
        XCTAssertEqual(pcmMode, .pcm)
        XCTAssertFalse(engine.usesDSDCarrier)
        XCTAssertNotNil(engine.eqNode)
        let pcmGain = await player.targetProgramVolume(
            for: pcmSong, url: pcmURL, allowFileRead: true,
            isDSDCarrier: pcmMode == .dop,
            directProcessorFormatUnsupported: engine.directProcessorFormatUnsupported
        )
        XCTAssertEqual(pcmGain, ReplayGainPolicy.linearGain(gainDB: -6, peak: nil), accuracy: 0.0005)

        // 2. PCM -> DoP hand-off through real transition planning & output pipeline configuration.
        player.setQueue([pcmSong, dsdSong], startAt: 0)
        player.currentSong = pcmSong
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings.snapshot()), .restart)

        let dsdPlayID = UUID()
        player.playID = dsdPlayID
        let dsdMode = try await player.configureOutputPipeline(
            for: dsdSong, url: dsfURL, expectedPlayID: dsdPlayID, forceDSDToPCM: false
        )
        XCTAssertEqual(dsdMode, .dop)
        XCTAssertTrue(engine.usesDSDCarrier)
        XCTAssertNil(engine.eqNode)
        let dsdGain = await player.targetProgramVolume(
            for: dsdSong, url: dsfURL, allowFileRead: true,
            isDSDCarrier: dsdMode == .dop,
            directProcessorFormatUnsupported: engine.directProcessorFormatUnsupported
        )
        XCTAssertEqual(dsdGain, 1.0, accuracy: 0.0001)

        // 3. Unsupported >8-ch Float32 format through REAL gapless successor preparation:
        //    engine reports directProcessorFormatUnsupported and successor samples must NOT be scaled.
        let routeRate = engine.predictedHardwareSampleRate(afterRequesting: 48_000)
        let sampleRate = routeRate > 0 ? routeRate : 48_000
        try writeConstantFloatWAV(to: multiAURL, sampleRate: sampleRate, channels: 10, frames: 4096, amplitude: 0.5)
        try writeConstantFloatWAV(to: multiBURL, sampleRate: sampleRate, channels: 10, frames: 4096, amplitude: 0.5)
        var multiASong = Song(
            id: "multiA-\(UUID())", title: "Multi10 A", duration: 1, fileFormat: .wav,
            filePath: "/Multi10A.wav", sourceID: sourceID, sampleRate: Int(sampleRate), bitDepth: 32
        )
        multiASong.replayGainTrackGain = -6
        var multiBSong = Song(
            id: "multiB-\(UUID())", title: "Multi10 B", duration: 1, fileFormat: .wav,
            filePath: "/Multi10B.wav", sourceID: sourceID, sampleRate: Int(sampleRate), bitDepth: 32
        )
        multiBSong.replayGainTrackGain = -6
        let layout10 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Unknown | 10))
        let format10 = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout10
        )
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: format10,
            isDSDCarrier: false,
            includeDirectProcessor: true
        )
        XCTAssertTrue(engine.directProcessorFormatUnsupported)
        XCTAssertNil(engine.eqNode)
        XCTAssertFalse(player.replayGainPlaybackInfo.supported)

        player.setQueue([multiASong, multiBSong], startAt: 0)
        player.currentSong = multiASong
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings.snapshot()), .seamless)
        let gaplessPlayID = UUID()
        player.playID = gaplessPlayID
        try engine.start()
        let ticket = player.beginAutomaticAdvanceTransport(itemID: multiASong.id, reason: "test-gapless-unsupported-format")
        let transition = GaplessTransitionState(queueGeneration: player.queueGeneration, advanceTicket: ticket)
        player.startGaplessPreparation(playID: gaplessPlayID, transition: transition)
        await player.gaplessPreparationTask?.value

        XCTAssertNotNil(transition.prepared, "Real gapless preparation should prepare the 10-channel successor")
        XCTAssertTrue(engine.play())
        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format10, frameCapacity: 1024))
        XCTAssertEqual(try graph.renderOffline(1024, to: rendered), .success)
        let outData = try XCTUnwrap(rendered.floatChannelData)
        var peak: Float = 0
        for i in 0..<Int(rendered.frameLength) { peak = max(peak, abs(outData[0][i])) }
        XCTAssertEqual(peak, 0.5, accuracy: 0.001,
                       "Unsupported direct-processor format must keep gapless successor samples unscaled at unity")
    }

    func testBypassTitlesAndNoticesDifferentiateDoPAndUnsupportedFormatAndPendingOptIn() throws {
        let suite = "hifi-titles-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .highFidelity
        let engine = makeOfflineEngine(defaults: defaults)
        engine.hardwareSupportsDoPCarrierOverride = { _ in true }
        defer { engine.stop() }
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("hifi-titles-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine,
            activateAudioSession: { _ in }
        )

        // Pending opt-in
        settings.highFidelityDirectDSPOptIn = false
        let optInTitle = try XCTUnwrap(player.directProcessingBypassTitle)
        let optInNotice = try XCTUnwrap(player.directProcessingBypassNotice)

        // DoP carrier
        settings.highFidelityDirectDSPOptIn = true
        let dopFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: dopFormat, isDSDCarrier: true)
        let dopTitle = try XCTUnwrap(player.directProcessingBypassTitle)
        let dopNotice = try XCTUnwrap(player.directProcessingBypassNotice)

        // Unsupported >8-ch format
        let layout10 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Unknown | 10))
        let format10 = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout10
        )
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format10, isDSDCarrier: false, includeDirectProcessor: true)
        let unsupportedTitle = try XCTUnwrap(player.directProcessingBypassTitle)
        let unsupportedNotice = try XCTUnwrap(player.directProcessingBypassNotice)

        XCTAssertNotEqual(unsupportedTitle, dopTitle, "Unsupported-format bypass must not show DoP title")
        XCTAssertNotEqual(unsupportedNotice, dopNotice, "Unsupported-format bypass must not show DoP notice")
        XCTAssertNotEqual(optInTitle, dopTitle)
        XCTAssertNotEqual(optInNotice, dopNotice)
    }
}
