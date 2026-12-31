import AVFoundation
import Foundation
import Observation
import XCTest
#if !PRIMUSE_AUDIO_VOLUME_SMOKE
import PrimuseKit
@testable import Primuse
#endif

final class AudioEngineVolumeTests: XCTestCase {
    @MainActor
    func testRejectedDSDStartupRebuildsPCMWithoutKeepingCarrierState() throws {
        try withDefaults { defaults in
            var attempts = 0
            let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, startGraph: { _ in
                attempts += 1
                if attempts == 1 {
                    throw NSError(domain: NSOSStatusErrorDomain, code: -10868)
                }
            })
            defer { engine.stop() }
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

            XCTAssertFalse(try engine.prepareDSDCarrier(format))
            XCTAssertEqual(attempts, 1)
            XCTAssertFalse(engine.usesDSDCarrier)
            XCTAssertFalse(engine.isSetUp)
            XCTAssertNil(engine.outputFormat)

            try engine.configure(outputMode: .highFidelity, directSourceFormat: format, isDSDCarrier: false)
            try engine.start()
            XCTAssertEqual(attempts, 2)
            XCTAssertFalse(engine.usesDSDCarrier)
            XCTAssertEqual(engine.outputFormat, format)
            XCTAssertNil(engine.effectsMainMixer)

            XCTAssertTrue(try engine.prepareDSDCarrier(format))
            XCTAssertEqual(attempts, 3, "A later usable route must still be able to prepare DoP")
            XCTAssertTrue(engine.usesDSDCarrier)
        }
    }

    @MainActor
    func testCancelledDSDStartupDoesNotBecomePCMFallback() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, startGraph: { _ in
                throw CancellationError()
            })
            defer { engine.stop() }
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            XCTAssertThrowsError(try engine.prepareDSDCarrier(format)) { error in
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertFalse(engine.usesDSDCarrier)
            XCTAssertFalse(engine.isSetUp)
            XCTAssertNil(engine.outputFormat)
        }
    }

    #if os(iOS)
    @MainActor
    func testRejectedDoPConnectionLeavesPCMUsable() throws {
        try withDefaults { defaults in
            var starts = 0
            let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, startGraph: { _ in
                starts += 1
            }, connectDirectOutput: { graph, player, format in
                if format.commonFormat == .otherFormat {
                    throw NSError(domain: NSOSStatusErrorDomain, code: -10868)
                }
                try AudioEngine.connect(player, to: graph.outputNode, format: format, in: graph)
            })
            defer { engine.stop() }
            var description = AudioStreamBasicDescription(
                mSampleRate: 176_400,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
                    | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian,
                mBytesPerPacket: 3, mFramesPerPacket: 1, mBytesPerFrame: 3,
                mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
            )
            let carrier = try XCTUnwrap(AVAudioFormat(streamDescription: &description))
            XCTAssertFalse(try engine.prepareDSDCarrier(carrier))
            XCTAssertEqual(starts, 0, "Rejected connections must not reach startup")
            XCTAssertFalse(engine.usesDSDCarrier)
            XCTAssertNil(engine.outputFormat)
            let pcm = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            try engine.configure(outputMode: .highFidelity, directSourceFormat: pcm, isDSDCarrier: false)
            try engine.start()
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(engine.outputFormat, pcm)
            XCTAssertFalse(engine.usesDSDCarrier)
        }
    }
    #endif

    @MainActor
    func testVolumeChangesBeforePlaybackPreparesAnAudioGraph() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            XCTAssertNil(engine.outputFormat)

            for volume: Float in [0.216, 0.73, 0, 1] {
                engine.volume = volume
                XCTAssertEqual(engine.volume, volume, accuracy: 0.0001)
                XCTAssertEqual(defaults.float(forKey: "primuse_volume"), volume, accuracy: 0.0001)
                XCTAssertNil(engine.outputFormat)
                XCTAssertNil(engine.effectsMainMixer)
            }
        }
    }

    @MainActor
    func testVolumeChangeInvalidatesObservationWithoutAnAudioGraph() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            let changed = expectation(description: "Visible volume changes")
            withObservationTracking {
                _ = engine.volume
            } onChange: {
                changed.fulfill()
            }

            engine.volume = 0.35

            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 0.1), .completed)
            XCTAssertEqual(engine.volume, 0.35, accuracy: 0.0001)
            XCTAssertNil(engine.outputFormat)
        }
    }

    @MainActor
    func testContinuousChangesPublishImmediatelyAndSaveOnlyTheFinalValue() throws {
        try withDefaults { defaults in
            defaults.set(Float(0.27), forKey: "primuse_volume")
            let engine = AudioEngine(volumeDefaults: defaults)
            let changed = expectation(description: "Volume updates during tracking")
            withObservationTracking {
                _ = engine.volume
            } onChange: {
                changed.fulfill()
            }

            for step in 0...300 {
                let volume = Float(step) / 300
                engine.setVolume(volume, persist: false)
                XCTAssertEqual(engine.volume, volume, accuracy: 0.0001)
                XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.27, accuracy: 0.0001)
            }

            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 0.1), .completed)
            engine.persistVolume()
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 1)
            XCTAssertNil(engine.outputFormat)
        }
    }

    @MainActor
    func testRepeatedValuesDoNotInvalidateVolumeObservation() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 1
            let changed = expectation(description: "Unchanged volume does not redraw")
            changed.isInverted = true
            withObservationTracking {
                _ = engine.volume
            } onChange: {
                changed.fulfill()
            }

            for value: Float in [1, 1, 2, .nan, .infinity] {
                engine.volume = value
            }

            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 0.02), .completed)
        }
    }

    @MainActor
    func testOutOfRangeAndNonfiniteValuesDoNotCorruptVolume() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 0.4
            for invalid: Float in [.nan, .infinity, -.infinity] {
                engine.volume = invalid
                XCTAssertEqual(engine.volume, 0.4, accuracy: 0.0001)
                XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.4, accuracy: 0.0001)
            }
            engine.volume = 2
            XCTAssertEqual(engine.volume, 1)
            engine.volume = -1
            XCTAssertEqual(engine.volume, 0)
        }
    }

    #if os(macOS)
    @MainActor
    func testTrackingChangesMixerBeforeSavingAndSurvivesGraphRebuild() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 0.3
            try engine.configure(outputMode: .effects, isDSDCarrier: false)
            engine.setVolume(0.72, persist: false)

            XCTAssertEqual(try XCTUnwrap(engine.effectsMainMixer).outputVolume, 0.72, accuracy: 0.0001)
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.3, accuracy: 0.0001)
            engine.markHardwareConfigurationChanged()
            try engine.configure(outputMode: .effects, isDSDCarrier: false)
            XCTAssertEqual(try XCTUnwrap(engine.effectsMainMixer).outputVolume, 0.72, accuracy: 0.0001)

            engine.persistVolume()
            XCTAssertEqual(AudioEngine(volumeDefaults: defaults).volume, 0.72, accuracy: 0.0001)
        }
    }

    @MainActor
    func testRestoresSavedVolumeBeforePlaybackStarts() throws {
        try withDefaults { defaults in
            defaults.set(Float(0.27), forKey: "primuse_volume")
            let engine = AudioEngine(volumeDefaults: defaults)
            XCTAssertEqual(engine.volume, 0.27, accuracy: 0.0001)
            XCTAssertNil(engine.outputFormat)

            engine.volume = 0.63
            let restored = AudioEngine(volumeDefaults: defaults)
            XCTAssertEqual(restored.volume, 0.63, accuracy: 0.0001)
            XCTAssertNil(restored.outputFormat)
        }
    }

    @MainActor
    func testGraphSetupAndHardwareRebuildApplyRequestedVolume() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 0.32
            try engine.configure(outputMode: .effects, isDSDCarrier: false)
            let originalMixer = try XCTUnwrap(engine.effectsMainMixer)
            XCTAssertEqual(originalMixer.outputVolume, 0.32, accuracy: 0.0001)

            engine.volume = 0.58
            XCTAssertEqual(originalMixer.outputVolume, 0.58, accuracy: 0.0001)
            engine.markHardwareConfigurationChanged()
            try engine.configure(outputMode: .effects, isDSDCarrier: false)

            let rebuiltMixer = try XCTUnwrap(engine.effectsMainMixer)
            XCTAssertFalse(rebuiltMixer === originalMixer)
            XCTAssertEqual(rebuiltMixer.outputVolume, 0.58, accuracy: 0.0001)
            XCTAssertEqual(engine.volume, 0.58, accuracy: 0.0001)
        }
    }

    @MainActor
    func testHighFidelityAppliesApplicationGainAndRestoresEffectsVolume() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 0.43
            try engine.configure(outputMode: .highFidelity, isDSDCarrier: false)
            XCTAssertNil(engine.effectsMainMixer)
            // 直通图没有混音器,频谱 tap 改挂在主播放节点上,否则声音响应画面永远静止。
            XCTAssertTrue(engine.visualizerTapNode is AVAudioPlayerNode)
            XCTAssertFalse(engine.usesDSDCarrier)
            // 直通 PCM 的增益走输出单元的应用级音量。这台机器上写得进去就该显示
            // 用户设定值,写不进去时控件会退回禁用,显示满格才诚实。
            if engine.applicationGainIsAvailable {
                XCTAssertEqual(engine.volume, 0.43, accuracy: 0.0001)
            } else {
                XCTAssertEqual(engine.volume, 1)
            }

            try engine.configure(outputMode: .effects, isDSDCarrier: false)
            XCTAssertEqual(engine.volume, 0.43, accuracy: 0.0001)
            let mixer = try XCTUnwrap(engine.effectsMainMixer)
            XCTAssertEqual(mixer.outputVolume, 0.43, accuracy: 0.0001)
            XCTAssertTrue(engine.visualizerTapNode === mixer)
        }
    }

    @MainActor
    func testDSDCarrierGraphStaysAtUnityGain() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults)
            engine.volume = 0.43
            let carrier = try XCTUnwrap(
                AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2)
            )
            try engine.configure(
                outputMode: .highFidelity,
                directSourceFormat: carrier,
                isDSDCarrier: true
            )
            // DSD 的样本里装的是 1bit 码流,乘任何系数都会变成噪声。
            XCTAssertTrue(engine.usesDSDCarrier)
            XCTAssertFalse(engine.applicationGainIsAvailable)
            XCTAssertEqual(engine.volume, 1)

            // 用户音量本身没丢,换回能加增益的图就该原样回来。
            try engine.configure(outputMode: .effects, isDSDCarrier: false)
            XCTAssertFalse(engine.usesDSDCarrier)
            XCTAssertEqual(engine.volume, 0.43, accuracy: 0.0001)
        }
    }
    #endif

    #if os(iOS)
    @MainActor
    func testApplicationGainStaysAtUnityUntilAppVolumeIsEnabled() throws {
        try withDefaults { defaults in
            defaults.set(Float(0.2), forKey: "primuse_volume")
            let engine = AudioEngine(volumeDefaults: defaults)
            XCTAssertEqual(engine.volume, 1)
            engine.volume = 0.4

            engine.restoreVolume()

            XCTAssertEqual(engine.volume, 1)
            XCTAssertNil(engine.outputFormat)

            // 打开「应用内音量」接着用存着的值,重建图时保持;关掉回到单位增益,存着的值留到下次打开。
            XCTAssertEqual(try XCTUnwrap(engine.setApplicationVolumeEnabled(true)), 0.4, accuracy: 0.0001)
            XCTAssertEqual(engine.volume, 0.4, accuracy: 0.0001)
            XCTAssertNil(engine.setApplicationVolumeEnabled(true))
            engine.restoreVolume()
            XCTAssertEqual(engine.userVolume, 0.4, accuracy: 0.0001)

            XCTAssertEqual(engine.setApplicationVolumeEnabled(false), 1)
            XCTAssertEqual(engine.userVolume, 1)
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.4, accuracy: 0.0001)
            engine.restoreVolume()
            XCTAssertEqual(engine.userVolume, 1)
            XCTAssertNil(engine.outputFormat)
        }
    }
    #endif

    #if os(iOS) && !PRIMUSE_AUDIO_VOLUME_SMOKE
    /// #81: an interruption or a route change stops the engine but leaves the
    /// silent node attached; asking for the keep-alive again must bring it back.
    @MainActor
    func testSilentKeepAliveStoppedByTheSystemStartsAgain() throws {
        try withDefaults { defaults in
            let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
            defer {
                engine.stopSilenceKeepAlive()
                engine.stop()
            }
            engine.startSilenceKeepAlive()
            try XCTSkipUnless(engine.isSilenceKeepAliveRunning, "This host cannot start an audio engine")

            (engine.standaloneKeepAliveEngine ?? engine.engine)?.stop()
            XCTAssertTrue(engine.isSilenceKeepAliveActive)
            XCTAssertFalse(engine.isSilenceKeepAliveRunning)

            engine.startSilenceKeepAlive(restartingIfStalled: true)
            XCTAssertTrue(engine.isSilenceKeepAliveRunning)
        }
    }

    @MainActor
    private func volumeControlPlayer(defaults: UserDefaults, enabled: Bool = true) -> AudioPlayerService {
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .effects
        settings.applicationVolumeEnabled = enabled
        return AudioPlayerService(
            playbackSettings: settings,
            audioEngine: AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
        )
    }

    @MainActor
    private func saveControlHandlers(_ bridge: PrimuseIntentBridge) -> @MainActor () -> Void {
        let adjust = bridge.adjustApplicationVolume
        let setPreference = bridge.setPlaybackPreference
        return {
            bridge.adjustApplicationVolume = adjust
            bridge.setPlaybackPreference = setPreference
        }
    }

    @MainActor
    func testLiveMixingAndAppVolumeReachTheSessionAndMixerBeforeTheNextCommand() throws {
        try withDefaults { defaults in
            let manager = AudioSessionManager.shared
            let mixing = manager.mixesWithOthersRequested
            let carPlay = manager.isCarPlayActive
            defer { manager.setMixingPreference(requested: mixing, carPlayActive: carPlay) }
            manager.setMixingPreference(requested: false, carPlayActive: false)
            manager.prepareForPlayback()
            defaults.set(Float(0.25), forKey: "primuse_volume")
            let player = volumeControlPlayer(defaults: defaults, enabled: false)
            defer { player.audioEngine.stop() }
            try player.audioEngine.configure(outputMode: .effects, isDSDCarrier: false)
            let mixer = try XCTUnwrap(player.audioEngine.effectsMainMixer)
            let session = AVAudioSession.sharedInstance()
            XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertEqual(mixer.outputVolume, 1)

            player.playbackSettings.mixesWithOtherAudio = true
            player.playbackSettings.applicationVolumeEnabled = true
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertTrue(player.showsApplicationVolume)
            XCTAssertEqual(mixer.outputVolume, 0.25, accuracy: 0.0001)
            player.adjustAppVolumeFromControlCenter(increase: false)
            XCTAssertEqual(mixer.outputVolume, 0.2025, accuracy: 0.0001)

            player.playbackSettings.mixesWithOtherAudio = false
            XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertEqual(mixer.outputVolume, 0.2025, accuracy: 0.0001)
            player.playbackSettings.outputMode = .highFidelity
            XCTAssertFalse(player.showsApplicationVolume)
            XCTAssertEqual(mixer.outputVolume, 1)
            player.playbackSettings.outputMode = .effects
            XCTAssertTrue(player.showsApplicationVolume)
            XCTAssertEqual(mixer.outputVolume, 0.2025, accuracy: 0.0001)
            player.playbackSettings.applicationVolumeEnabled = false
            XCTAssertFalse(player.showsApplicationVolume)
            XCTAssertEqual(mixer.outputVolume, 1)
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.2025, accuracy: 0.0001)
        }
    }

    @MainActor
    func testControlCenterPreferencesRoundTripWithPlaybackSettings() async throws {
        let suite = "audio-preference-controls-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Float(0.25), forKey: "primuse_volume")
        let session = AudioSessionManager.shared
        let mixing = session.mixesWithOthersRequested
        let carPlay = session.isCarPlayActive
        defer { session.setMixingPreference(requested: mixing, carPlayActive: carPlay) }
        let player = volumeControlPlayer(defaults: defaults, enabled: false)
        let bridge = PrimuseIntentBridge.shared
        let restore = saveControlHandlers(bridge)
        defer { restore() }
        let volume = PlaybackPreferenceControl.appVolume
        let mix = PlaybackPreferenceControl.mixWithOthers
        let volumeReady = XCTestExpectation(description: "Saved app gain is available for control buttons")
        let mixingOff = XCTestExpectation(description: "In-app mixing change reaches Control Center")
        var reloads: [String] = []
        player.connectAppVolumeControls(to: bridge, defaults: defaults) { kind in
            reloads.append(kind)
            if kind == AppVolumeControlState.upKind, AppVolumeControlState.percent(in: defaults) == 50 {
                volumeReady.fulfill()
            }
            if kind == mix.kind, !mix.enabled(in: defaults) { mixingOff.fulfill() }
        }

        _ = try await PrimuseSetMixWithOthersIntent(value: true).perform()
        XCTAssertTrue(player.playbackSettings.mixesWithOtherAudio)
        XCTAssertTrue(session.mixesWithOthersRequested)
        XCTAssertTrue(mix.enabled(in: defaults))
        XCTAssertFalse(volume.enabled(in: defaults))
        XCTAssertNil(AppVolumeControlState.percent(in: defaults))
        _ = try await PrimuseSetAppVolumeIntent(value: true).perform()
        XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 50)
        _ = try await PrimuseSetAppVolumeIntent(value: true).perform()
        XCTAssertTrue(player.playbackSettings.applicationVolumeEnabled)
        XCTAssertTrue(volume.enabled(in: defaults))
        XCTAssertEqual(reloads.filter { $0 == volume.kind }.count, 1)
        player.playbackSettings.mixesWithOtherAudio = false
        let result = await XCTWaiter.fulfillment(of: [volumeReady, mixingOff], timeout: 3)
        XCTAssertEqual(result, .completed)
        XCTAssertFalse(mix.enabled(in: defaults))
        XCTAssertEqual(player.audioEngine.userVolume, 0.25)

        _ = try await PrimuseSetAppVolumeIntent(value: false).perform()
        XCTAssertFalse(player.playbackSettings.applicationVolumeEnabled)
        XCTAssertNil(AppVolumeControlState.percent(in: defaults))
        _ = try await PrimuseAdjustAppVolumeIntent(increase: true).perform()
        XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.25)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.currentSong)
    }

    @MainActor
    func testControlCenterAppVolumeIntentUsesSliderStepsWithoutStartingPlayback() async throws {
        let suite = "app-volume-control-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = volumeControlPlayer(defaults: defaults)
        player.setPlaybackVolume(0.25)
        let bridge = PrimuseIntentBridge.shared
        let restore = saveControlHandlers(bridge)
        defer { restore() }
        var reloads: [String] = []
        let sliderChanged = XCTestExpectation(description: "Control Center refreshed after an in-app adjustment")
        player.connectAppVolumeControls(to: bridge, defaults: defaults) { kind in
            reloads.append(kind)
            if kind == AppVolumeControlState.upKind, AppVolumeControlState.percent(in: defaults) == 30 {
                sliderChanged.fulfill()
            }
        }
        XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 50)
        reloads.removeAll()

        _ = try await PrimuseAdjustAppVolumeIntent(increase: false).perform()
        XCTAssertEqual(player.audioEngine.userVolume, 0.2025, accuracy: 0.000001)
        XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.2025, accuracy: 0.000001)
        XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 45)
        XCTAssertEqual(reloads, [], "Reloading during a press keeps the button busy before the next one")
        for expected in [40, 35] {
            _ = try await PrimuseAdjustAppVolumeIntent(increase: false).perform()
            XCTAssertEqual(AppVolumeControlState.percent(in: defaults), expected, "Every press counts at once")
        }
        XCTAssertEqual(reloads, [])
        try await Task.sleep(for: AppVolumeControlReloads.quietPeriod + .milliseconds(400))
        XCTAssertEqual(reloads, [AppVolumeControlState.upKind], "The other button catches up once, after the last press")

        for _ in 0..<2 { _ = try await PrimuseAdjustAppVolumeIntent(increase: true).perform() }
        _ = try await PrimuseAdjustAppVolumeIntent(increase: true).perform()
        XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 50)
        XCTAssertEqual(player.audioEngine.userVolume, 0.25, accuracy: 0.000001)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.currentSong)

        player.setPlaybackVolume(0.09)
        let result = await XCTWaiter.fulfillment(of: [sliderChanged], timeout: 3)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 30)
    }

    @MainActor
    func testControlCenterAppVolumeClampsAndReachesSilence() throws {
        try withDefaults { defaults in
            let player = volumeControlPlayer(defaults: defaults)
            player.setPlaybackVolume(1)
            for _ in 0..<20 { player.adjustAppVolumeFromControlCenter(increase: false) }
            XCTAssertEqual(player.audioEngine.userVolume, 0)
            player.adjustAppVolumeFromControlCenter(increase: false)
            XCTAssertEqual(player.audioEngine.userVolume, 0)
            player.adjustAppVolumeFromControlCenter(increase: true)
            XCTAssertEqual(player.audioEngine.userVolume, 0.0025, accuracy: 0.000001)
            for _ in 1..<20 { player.adjustAppVolumeFromControlCenter(increase: true) }
            XCTAssertEqual(player.audioEngine.userVolume, 1)
            player.adjustAppVolumeFromControlCenter(increase: true)
            XCTAssertEqual(player.audioEngine.userVolume, 1)
        }
    }

    @MainActor
    func testControlCenterRejectsStaleVolumeActionsOnUnavailableRoutes() throws {
        try withDefaults { defaults in
            defaults.set(Float(0.25), forKey: "primuse_volume")
            let disabled = volumeControlPlayer(defaults: defaults, enabled: false)
            disabled.adjustAppVolumeFromControlCenter(increase: false)
            XCTAssertNil(disabled.controlCenterVolumePosition)
            XCTAssertEqual(disabled.audioEngine.userVolume, 1)
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.25)

            let player = volumeControlPlayer(defaults: defaults)
            let bridge = PrimuseIntentBridge.shared
            let restore = saveControlHandlers(bridge)
            defer { restore() }
            player.connectAppVolumeControls(to: bridge, defaults: defaults) { _ in }
            XCTAssertEqual(AppVolumeControlState.percent(in: defaults), 50)
            player.castingRenderer = RemoteRenderer(
                udn: "volume-test", friendlyName: "Receiver", host: "localhost",
                location: try XCTUnwrap(URL(string: "http://localhost/renderer")), lastSeen: Date()
            )
            bridge.adjustApplicationVolume(true)
            XCTAssertNil(AppVolumeControlState.percent(in: defaults))
            XCTAssertEqual(player.audioEngine.userVolume, 0.25)
            player.castingRenderer = nil
            player.currentSong = Song(
                id: "system-song", title: "Test", duration: 30, fileFormat: .m4a,
                filePath: "test.m4a", sourceID: AppleMusicLibraryService.systemSourceID
            )
            bridge.adjustApplicationVolume(false)
            XCTAssertNil(player.controlCenterVolumePosition)
            XCTAssertEqual(player.audioEngine.userVolume, 0.25)
            player.currentSong = nil
            player.playbackSettings.outputMode = .highFidelity
            bridge.adjustApplicationVolume(true)
            XCTAssertNil(player.controlCenterVolumePosition)
            XCTAssertTrue(PlaybackPreferenceControl.appVolume.enabled(in: defaults))
            XCTAssertNil(AppVolumeControlState.percent(in: defaults))
            player.playbackSettings.outputMode = .effects
            player.playbackSettings.applicationVolumeEnabled = false
            bridge.adjustApplicationVolume(false)
            XCTAssertNil(player.controlCenterVolumePosition)
            XCTAssertEqual(defaults.float(forKey: "primuse_volume"), 0.25)
        }
    }
    #endif

    #if !PRIMUSE_AUDIO_VOLUME_SMOKE
    @MainActor
    func testDoPAndPCMHandOffDerivesReplayGainFromPreparedTrack() async throws {
        let suite = "replaygain-handoff-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .highFidelity
        settings.replayGainEnabled = true
        settings.replayGainMode = .track
        let sessionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("replaygain-handoff-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, connectDirectOutput: {
            graph, source, format in
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: format, in: graph)
        })
        defer { engine.stop() }
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine
        )
        let eqService = player.equalizerService
        let previousEQEnabled = eqService.isEnabled
        defer { eqService.setEnabled(previousEQEnabled) }
        eqService.setEnabled(false)

        var pcmSong = Song(
            id: UUID().uuidString,
            title: "PCM Track",
            duration: 30,
            fileFormat: .flac,
            filePath: "pcm.flac",
            sourceID: "test"
        )
        pcmSong.replayGainTrackGain = -6
        var dsdSong = Song(
            id: UUID().uuidString,
            title: "DSD Track",
            duration: 30,
            fileFormat: .dsf,
            filePath: "dsd.dsf",
            sourceID: "test"
        )
        dsdSong.replayGainTrackGain = -6

        // DoP -> PCM: while the running graph is still a DoP carrier, preparing
        // the next PCM track must still resolve its ReplayGain volume.
        let dopFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        try engine.configure(outputMode: .highFidelity, directSourceFormat: dopFormat, isDSDCarrier: true)
        player.currentSong = dsdSong
        XCTAssertTrue(engine.usesDSDCarrier)
        XCTAssertFalse(player.replayGainPlaybackInfo.isActive)
        XCTAssertFalse(player.replayGainPlaybackInfo.showsBadge)
        XCTAssertNil(player.highFidelityDirectStatusNotice)
        XCTAssertTrue(player.shouldApplyReplayGain(settings.snapshot(), isDSDCarrier: false, directProcessorFormatUnsupported: false))
        let pcmTarget = await player.targetProgramVolume(
            for: pcmSong,
            url: URL(fileURLWithPath: "/unused.flac"),
            allowFileRead: false,
            isDSDCarrier: false,
            directProcessorFormatUnsupported: player.audioEngine.directProcessorFormatUnsupported
        )
        XCTAssertEqual(pcmTarget, ReplayGainPolicy.linearGain(gainDB: -6, peak: nil), accuracy: 0.0001)

        // Rebuild into the High-Fidelity PCM direct processor and verify active notice.
        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: pcmFormat,
            isDSDCarrier: false,
            includeDirectProcessor: true
        )
        player.currentSong = pcmSong
        engine.applyProgramVolume(pcmTarget)
        XCTAssertEqual(engine.primaryProgramVolume, pcmTarget, accuracy: 0.0001)
        XCTAssertTrue(player.replayGainPlaybackInfo.isActive)
        XCTAssertTrue(player.replayGainPlaybackInfo.showsBadge)
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(localized: "output_mode_high_fidelity_rg_active_notice")
        )

        // PCM -> DoP: while the running graph is still PCM with ReplayGain active,
        // preparing the next DoP track must resolve unity gain.
        XCTAssertFalse(engine.usesDSDCarrier)
        XCTAssertFalse(player.shouldApplyReplayGain(settings.snapshot(), isDSDCarrier: true, directProcessorFormatUnsupported: false))
        let dopTarget = await player.targetProgramVolume(
            for: dsdSong,
            url: URL(fileURLWithPath: "/unused.dsf"),
            allowFileRead: false,
            isDSDCarrier: true,
            directProcessorFormatUnsupported: player.audioEngine.directProcessorFormatUnsupported
        )
        XCTAssertEqual(dopTarget, 1, accuracy: 0.0001)

        // With EQ also enabled on High-Fidelity PCM, the notice reports both.
        eqService.setEnabled(true)
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(localized: "output_mode_high_fidelity_eq_rg_active_notice")
        )
        settings.replayGainEnabled = false
        XCTAssertEqual(
            player.highFidelityDirectStatusNotice,
            String(localized: "output_mode_high_fidelity_eq_active_notice")
        )
        eqService.setEnabled(false)
        XCTAssertNil(player.highFidelityDirectStatusNotice)
    }
    #endif

    @MainActor
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "audio-engine-volume-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
