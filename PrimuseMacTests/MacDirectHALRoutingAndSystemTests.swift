import AppKit
import AVFoundation
import CoreAudio
import IOKit.pwr_mgt
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacDirectHALRoutingAndSystemTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "mac-wave2-audio-sys-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        ScreenWakeLeases.resetForTesting()
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func makeSettings() -> PlaybackSettingsStore {
        PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
    }

    private func makeEngine(
        connectDirectOutput: (@MainActor (AVAudioEngine, AVAudioNode, AVAudioFormat) throws -> Void)? = nil
    ) -> AudioEngine {
        if let connectDirectOutput {
            return AudioEngine(
                volumeDefaults: defaults,
                outputDefaults: defaults,
                connectDirectOutput: connectDirectOutput
            )
        }
        return AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
    }

    // MARK: - AUD-P1-1: Direct HAL vs 64-bit EQ / ReplayGain precedence

    func testDirectHALBypassesEQAndReplayGainWhenEligibleAndSurfacesConsistentNotices() throws {
        let settings = makeSettings()
        XCTAssertTrue(settings.highFidelityDirectDSPOptIn)
        settings.outputMode = .highFidelity
        settings.replayGainEnabled = true
        settings.coreAudioDirectHALEnabled = true

        let sessionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave2-aud-p1-1-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }

        let wiredID: AudioDeviceID = 701
        let airPlayID: AudioDeviceID = 702
        let engine = makeEngine()
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceUID: { id in id == wiredID ? "uid-wired" : (id == airPlayID ? "uid-airplay" : nil) },
            deviceIDForUID: { uid in uid == "uid-wired" ? wiredID : (uid == "uid-airplay" ? airPlayID : nil) },
            deviceIsAlive: { $0 == wiredID || $0 == airPlayID },
            systemDefaultDeviceID: { wiredID },
            isAirPlay: { $0 == airPlayID },
            isSystemManagedWireless: { $0 == airPlayID },
            nominalSampleRate: { _ in 96_000 }
        )
        engine.coreAudioDirectHALRequested = true

        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine
        )
        let prevEQ = player.equalizerService.isEnabled
        defer { player.equalizerService.setEnabled(prevEQ) }
        player.equalizerService.setEnabled(true)

        let snap = settings.snapshot()
        // Non-exclusive <=384 kHz stays on AVAudioEngine, so 64-bit EQ/ReplayGain remain enabled.
        XCTAssertTrue(player.shouldIncludeDirectProcessor(graphMode: .highFidelity, settings: snap, targetSampleRate: 96_000))
        // Non-exclusive >384 kHz (768 kHz PCM) on wired DAC is Direct HAL eligible -> bypasses EQ/ReplayGain.
        XCTAssertFalse(player.shouldIncludeDirectProcessor(graphMode: .highFidelity, settings: snap, targetSampleRate: 768_000))
        XCTAssertEqual(engine.activeMaximumPCMSampleRate(hasDirectDSPProcessing: false), CoreAudioDirectOutputPolicy.maximumPCMSampleRate)

        // Wireless route (AirPlay) is never Direct HAL eligible -> EQ/ReplayGain remain enabled even at 768 kHz.
        engine.setOutputSelectionState(followsSystem: false, deviceUID: "uid-airplay")
        XCTAssertTrue(player.shouldIncludeDirectProcessor(graphMode: .highFidelity, settings: snap, targetSampleRate: 768_000))
        engine.setOutputSelectionState(followsSystem: false, deviceUID: "uid-wired")

        // When Direct HAL is actively driving output, UI notices & ReplayGain/EQ bypass flags agree.
        engine.usesCoreAudioDirectBackend = true
        XCTAssertTrue(player.isEqualizerBypassedByOutput)
        XCTAssertEqual(player.directProcessingBypassTitle, String(localized: "coreaudio_direct_hal_title"))
        XCTAssertEqual(player.directProcessingBypassNotice, String(localized: "coreaudio_direct_hal_dsp_inactive"))
        XCTAssertNil(player.highFidelityDirectStatusNotice)
        XCTAssertFalse(player.needsHighFidelityDirectDSPOptIn)
        XCTAssertFalse(player.shouldApplyReplayGain(snap, isDSDCarrier: false, directProcessorFormatUnsupported: false))
        engine.usesCoreAudioDirectBackend = false
    }

    // MARK: - AUD-P1-2: Multi-stream extra DMA buffer zeroing & non-interleaved nil mData

    func testMultiStreamInterleavedZeroesExtraStreamDuringPlaybackAndDoPIdle() throws {
        let format = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 6
        )
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: format,
            sampleRate: 176_400,
            isDSDCarrier: true
        )
        defer { backend.tearDown() }

        let frames = 16
        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)))
        buf.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            let word: Int32 = i.isMultiple(of: 2) ? 0x05_1234 : 0xFA_5678
            let signed = (word & 0x80_0000) != 0 ? (word | ~0x00FF_FFFF) : word
            let sample = Float(signed) / 8_388_608.0
            buf.floatChannelData![0][i] = sample
            buf.floatChannelData![1][i] = sample
        }
        backend.enqueue(buffer: buf, startFrame: 0, endFrame: Int64(frames), completionHandler: nil)

        var primaryStream = [UInt8](repeating: 0, count: frames * 6)
        var extraStream = [UInt8](repeating: 0xAB, count: frames * 6)

        func renderBoth(playing: Bool) -> Int64 {
            primaryStream.withUnsafeMutableBytes { primaryRaw in
                extraStream.withUnsafeMutableBytes { extraRaw in
                    let abl = AudioBufferList.allocate(maximumBuffers: 2)
                    defer { free(abl.unsafeMutablePointer) }
                    abl[0] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(primaryRaw.count),
                        mData: primaryRaw.baseAddress
                    )
                    abl[1] = AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(extraRaw.count),
                        mData: extraRaw.baseAddress
                    )
                    return backend.renderOffline(into: abl.unsafeMutablePointer, playing: playing)
                }
            }
        }

        // Playing: primary stream has DoP words, extra stream MUST be zeroed.
        XCTAssertEqual(renderBoth(playing: true), Int64(frames))
        XCTAssertTrue(extraStream.allSatisfy { $0 == 0 }, "Extra DMA output stream must be zeroed while playing")
        XCTAssertTrue(primaryStream.contains { $0 != 0 })

        // Paused DoP idle: primary stream emits DoP idle words, extra stream MUST still be zeroed.
        extraStream = [UInt8](repeating: 0xCD, count: frames * 6)
        XCTAssertEqual(renderBoth(playing: false), 0)
        XCTAssertTrue(extraStream.allSatisfy { $0 == 0 }, "Extra DMA output stream must be zeroed during DoP idle")
        XCTAssertTrue(primaryStream.contains { $0 != 0 })
    }

    func testNonInterleavedNilChannelSlotNeverOverwritesChannel0AndZeroesExtraStream() throws {
        let format = CoreAudioHardwareSampleFormat(
            encoding: .float32,
            channelCount: 2,
            isInterleaved: false,
            isBigEndian: false,
            isNonMixable: false,
            bytesPerFrame: 4
        )
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: format,
            sampleRate: 48_000,
            isDSDCarrier: false
        )
        defer { backend.tearDown() }

        let frames = 8
        let pcmFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)))
        buf.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            buf.floatChannelData![0][i] = 0.25
            buf.floatChannelData![1][i] = -0.75
        }
        backend.enqueue(buffer: buf, startFrame: 0, endFrame: Int64(frames), completionHandler: nil)

        var ch0 = [Float](repeating: -1, count: frames)
        var extraStream = [UInt8](repeating: 0xEF, count: frames * 4)

        let rendered: Int64 = ch0.withUnsafeMutableBytes { ch0Raw in
            extraStream.withUnsafeMutableBytes { extraRaw in
                let abl = AudioBufferList.allocate(maximumBuffers: 3)
                defer { free(abl.unsafeMutablePointer) }
                abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(ch0Raw.count), mData: ch0Raw.baseAddress)
                abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: nil)
                abl[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(extraRaw.count), mData: extraRaw.baseAddress)
                return backend.renderOffline(into: abl.unsafeMutablePointer, playing: true)
            }
        }
        XCTAssertEqual(rendered, Int64(frames))
        for sample in ch0 {
            XCTAssertEqual(sample, 0.25, accuracy: 1e-6, "Channel 1 with nil mData must not overwrite channel 0")
        }
        XCTAssertTrue(extraStream.allSatisfy { $0 == 0 }, "Extra non-interleaved output stream must be zeroed")
    }

    // MARK: - AUD-P1-3: Target-ID routing, AirPlay switches, and DoP/>384kHz downgrade

    func testOutputSwitchResolvesTargetRouteBeforeSetUpAcrossAirPlayAndWired() throws {
        let wiredID: AudioDeviceID = 801
        let airPlayID: AudioDeviceID = 802
        var appliedDevices: [AudioDeviceID] = []

        let engine = makeEngine { graph, source, format in
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: format, in: graph)
        }
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceUID: { id in id == wiredID ? "uid-wired" : (id == airPlayID ? "uid-airplay" : nil) },
            deviceIDForUID: { uid in uid == "uid-wired" ? wiredID : (uid == "uid-airplay" ? airPlayID : nil) },
            deviceIsAlive: { $0 == wiredID || $0 == airPlayID },
            systemDefaultDeviceID: { wiredID },
            isAirPlay: { $0 == airPlayID },
            isSystemManagedWireless: { $0 == airPlayID },
            nominalSampleRate: { $0 == airPlayID ? 44_100 : 96_000 },
            applyOutputDevice: { id, _ in appliedDevices.append(id) }
        )

        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
            isDSDCarrier: false,
            preferAirPlaySampleBuffer: true
        )
        XCTAssertFalse(engine.usesAirPlaySampleBufferBackend)

        let configNotifications = OSAllocatedUnfairLock(initialState: 0)
        let selectionNotifications = OSAllocatedUnfairLock(initialState: 0)
        let cfgToken = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { _ in configNotifications.withLock { $0 += 1 } }
        let selToken = NotificationCenter.default.addObserver(
            forName: .primuseAudioOutputSelectionDidChange, object: nil, queue: nil
        ) { _ in selectionNotifications.withLock { $0 += 1 } }
        defer {
            NotificationCenter.default.removeObserver(cfgToken)
            NotificationCenter.default.removeObserver(selToken)
        }

        // Wired -> AirPlay: resolves AirPlay against target deviceID BEFORE setUp.
        try engine.setOutputDevice(deviceID: airPlayID)
        XCTAssertTrue(engine.usesAirPlaySampleBufferBackend)
        XCTAssertEqual(engine.selectedOutputDeviceUID, "uid-airplay")
        XCTAssertFalse(engine.followsSystemOutput)
        XCTAssertEqual(configNotifications.withLock { $0 }, 1)
        XCTAssertEqual(selectionNotifications.withLock { $0 }, 1)
        XCTAssertTrue(engine.ownsConfigurationChange(from: nil))
        XCTAssertFalse(engine.ownsConfigurationChange(from: nil))

        // AirPlay -> Wired: resolves wired against target deviceID BEFORE setUp (must NOT rebuild AirPlay).
        try engine.setOutputDevice(deviceID: wiredID)
        XCTAssertFalse(engine.usesAirPlaySampleBufferBackend)
        XCTAssertNotNil(engine.engine)
        XCTAssertEqual(engine.selectedOutputDeviceUID, "uid-wired")
        XCTAssertEqual(appliedDevices.last, wiredID)
        XCTAssertEqual(configNotifications.withLock { $0 }, 2)
        XCTAssertEqual(selectionNotifications.withLock { $0 }, 2)
    }

    func testOutputSwitchFromDoPAnd768kDACToWiredSpeakersDowngradesGracefullyWithoutRollback() throws {
        let dacID: AudioDeviceID = 811
        let speakersID: AudioDeviceID = 812
        let format705 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 705_600, channels: 2))
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        let dopHW = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )

        let engine = makeEngine { graph, source, format in
            // Built-in speakers reject >384 kHz on AVAudioEngine.
            if format.sampleRate > DirectPCMOutputSampleRatePolicy.maximumSampleRate {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            }
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: format, in: graph)
        }
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceUID: { id in id == dacID ? "uid-dac" : (id == speakersID ? "uid-speakers" : nil) },
            deviceIDForUID: { uid in uid == "uid-dac" ? dacID : (uid == "uid-speakers" ? speakersID : nil) },
            deviceIsAlive: { $0 == dacID || $0 == speakersID },
            systemDefaultDeviceID: { speakersID },
            isAirPlay: { _ in false },
            isSystemManagedWireless: { _ in false },
            nominalSampleRate: { $0 == dacID ? 705_600 : 48_000 },
            applyOutputDevice: { _, _ in }
        )
        engine.coreAudioDirectHALRequested = true
        engine.makeCoreAudioDirectBackendOverride = { [weak engine] fmt, isDSD in
            guard let engine, engine.effectiveOutputDeviceID == dacID else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            }
            let rate = fmt?.sampleRate ?? 705_600
            let backend = try CoreAudioDirectOutputBackend(offlineFormat: dopHW, sampleRate: rate, isDSDCarrier: isDSD)
            let outFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            return (backend, outFmt)
        }

        // 1) Active DSD256 DoP (705.6 kHz) on DAC -> switch to built-in speakers must succeed & downgrade.
        engine.setOutputSelectionState(followsSystem: false, deviceUID: "uid-dac")
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format705, isDSDCarrier: true)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        XCTAssertTrue(engine.usesDSDCarrier)

        try engine.setOutputDevice(deviceID: speakersID)
        XCTAssertEqual(engine.selectedOutputDeviceUID, "uid-speakers")
        XCTAssertFalse(engine.usesDSDCarrier)
        XCTAssertNil(engine.directSourceFormat)
        XCTAssertTrue(engine.hardwareConfigurationRequiresGraphRebuild)
        XCTAssertNotNil(engine.engine)

        // 2) Active 768 kHz PCM on DAC -> switch to built-in speakers must succeed & downgrade.
        engine.setOutputSelectionState(followsSystem: false, deviceUID: "uid-dac")
        engine.clearCoreAudioDirectFallback()
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format768, isDSDCarrier: false)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)

        try engine.setOutputDevice(deviceID: speakersID)
        XCTAssertEqual(engine.selectedOutputDeviceUID, "uid-speakers")
        XCTAssertNil(engine.directSourceFormat)
        XCTAssertTrue(engine.hardwareConfigurationRequiresGraphRebuild)
        XCTAssertNotNil(engine.engine)
    }

    // MARK: - AUD-P1-4: Immediate exclusive release & format restore on external playback handoff

    func testExternalPlaybackHandoffAndEngineStopImmediatelyRestoreFormatsAndClearSession() throws {
        let engine = makeEngine()
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceIsAlive: { _ in false },
            systemDefaultDeviceID: { nil }
        )
        let hw = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        var restoreCalls: [Bool] = []
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { restoreCalls.append($0) }

        func armDirectHALSession(deviceID: AudioDeviceID) throws {
            let backend = try CoreAudioDirectOutputBackend(offlineFormat: hw, sampleRate: 96_000, isDSDCarrier: false)
            engine.exclusiveOutputRequested = true
            engine.coreAudioDirectHALRequested = true
            engine.coreAudioDirectBackend = backend
            engine.usesCoreAudioDirectBackend = true
            engine.isSetUp = true
            engine.exclusiveSessionDeviceID = deviceID
            engine.exclusiveOutputController.registerOverridesForTesting(
                deviceID: deviceID, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
            )
            XCTAssertTrue(engine.play())
            XCTAssertTrue(engine.usesCoreAudioDirectBackend)
            XCTAssertTrue(backend.isPlaying)
        }

        // 1) Apple Music / Radio / MV / System AVPlayer handoff path.
        try armDirectHALSession(deviceID: 901)
        XCTAssertEqual(restoreCalls.count, 0)
        engine.releaseHardwareForExternalPlayback()
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertFalse(engine.isSetUp)
        XCTAssertNil(engine.exclusiveSessionDeviceID)
        XCTAssertEqual(restoreCalls, [true])

        // 2) Casting handoff path calls `audioEngine.stop()`.
        try armDirectHALSession(deviceID: 902)
        XCTAssertEqual(restoreCalls.count, 1)
        engine.stop()
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertFalse(engine.isSetUp)
        XCTAssertNil(engine.exclusiveSessionDeviceID)
        XCTAssertEqual(restoreCalls, [true, true])
    }

    // MARK: - AUD-P1-5: ScreenIdleHoldController user-activity guard & assertion ID reuse

    func testScreenWakeLeasesOnlyDeclareUserActivityWhenRequestedAndReuseOrReleaseAssertionID() {
        var declaredInputs: [IOPMAssertionID] = []
        var releasedIDs: [IOPMAssertionID] = []
        var nextReturnedID: IOPMAssertionID = 100

        ScreenWakeLeases.resetForTesting()
        ScreenWakeLeases.declareUserActivityHandler = { _, passedID in
            declaredInputs.append(passedID)
            nextReturnedID += 1
            return (kIOReturnSuccess, nextReturnedID)
        }
        ScreenWakeLeases.releaseUserActivityHandler = { id in
            releasedIDs.append(id)
            return kIOReturnSuccess
        }

        // Occlusion loss / app hide / sleep timer release: restartIdleCountdown == false -> zero user activity!
        ScreenWakeLeases.update(owner: "playback", holds: true)
        ScreenWakeLeases.update(owner: "playback", holds: false, restartIdleCountdown: false)
        XCTAssertTrue(declaredInputs.isEmpty)
        XCTAssertEqual(ScreenWakeLeases.userActivityAssertionID, 0)

        // Active user pause / linger expiry while visible: declares user activity & tracks returned assertionID.
        ScreenWakeLeases.update(owner: "playback", holds: true)
        ScreenWakeLeases.update(owner: "playback", holds: false, restartIdleCountdown: true)
        XCTAssertEqual(declaredInputs, [0])
        XCTAssertEqual(ScreenWakeLeases.userActivityAssertionID, 101)
        XCTAssertTrue(releasedIDs.isEmpty)

        // Re-acquiring hold releases the previous assertionID and clears it.
        ScreenWakeLeases.update(owner: "playback", holds: true)
        XCTAssertEqual(releasedIDs, [101])
        XCTAssertEqual(ScreenWakeLeases.userActivityAssertionID, 0)

        // Predicate verification across all release causes.
        let now = Date()
        XCTAssertFalse(ScreenIdleHoldController.shouldRestartSystemIdleCountdownOnRelease(
            isAppActive: false, stoppedBySleepTimer: false, isPlaying: true, playbackStoppedAt: nil, resumesOnInteraction: true
        ))
        XCTAssertFalse(ScreenIdleHoldController.shouldRestartSystemIdleCountdownOnRelease(
            isAppActive: true, stoppedBySleepTimer: true, isPlaying: false, playbackStoppedAt: now, resumesOnInteraction: false
        ))
        XCTAssertTrue(ScreenIdleHoldController.shouldRestartSystemIdleCountdownOnRelease(
            isAppActive: true, stoppedBySleepTimer: false, isPlaying: false, playbackStoppedAt: now, resumesOnInteraction: false
        ))
        XCTAssertTrue(ScreenIdleHoldController.shouldRestartSystemIdleCountdownOnRelease(
            isAppActive: true, stoppedBySleepTimer: false, isPlaying: true, playbackStoppedAt: nil, resumesOnInteraction: true
        ))
    }

    // MARK: - AUD-P1-6: ThemeService non-RGB crash safety & dynamic Light/Dark NSColor

    func testThemeServiceMacColorsHandlePatternColorSafelyAndAdaptToLightDarkAppearance() throws {
        // Pattern NSColor returns nil from usingColorSpace(.sRGB) — must NEVER raise NSInvalidArgumentException.
        let patternImage = NSImage(size: NSSize(width: 2, height: 2))
        let patternColor = Color(nsColor: NSColor(patternImage: patternImage))
        let patternForeground = ThemeService.macContrastingForeground(for: patternColor)
        let patternDarkened = ThemeService.macDarken(patternColor, factor: 0.55)
        XCTAssertNotNil(NSColor(patternForeground))
        XCTAssertNotNil(NSColor(patternDarkened))

        // Dynamic monochrome "white" accent: dark gray (0.11) in Light, pure white (1.0) in Dark.
        let dynamicWhite = AppThemePreferences.themeColor(hex: "FFFFFF")
        let contrasting = NSColor(ThemeService.macContrastingForeground(for: dynamicWhite))
        let darkened = NSColor(ThemeService.macDarken(dynamicWhite, factor: 0.55))

        func resolveBrightness(_ nsColor: NSColor, appearance name: NSAppearance.Name) throws -> CGFloat {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            var rgb: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                rgb = nsColor.usingColorSpace(.sRGB)
            }
            let resolved = try XCTUnwrap(rgb)
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            return b
        }

        // Light mode: dark accent (0.11) -> white foreground (1.0), very dark darkened shade (~0.06).
        XCTAssertEqual(try resolveBrightness(contrasting, appearance: .aqua), 1.0, accuracy: 0.01)
        XCTAssertEqual(try resolveBrightness(darkened, appearance: .aqua), 0.11 * 0.55, accuracy: 0.03)
        // Dark mode: white accent (1.0) -> black foreground (0.0), mid-gray darkened shade (~0.55).
        XCTAssertEqual(try resolveBrightness(contrasting, appearance: .darkAqua), 0.0, accuracy: 0.01)
        XCTAssertEqual(try resolveBrightness(darkened, appearance: .darkAqua), 0.55, accuracy: 0.03)
    }

    // MARK: - AUD-P1-7: PalveniConnect macOS wake & hide/unhide/becomeActive lifecycle

    func testPalveniConnectMacLifecycleInvalidatesWarmedUpOnWakeAndTracksHideUnhide() async {
        let pool = PalveniConnectEndpointPool()
        let workspaceCenter = NotificationCenter()
        let appCenter = NotificationCenter()
        let service = PalveniConnectService(
            defaults: defaults,
            endpoints: pool
        )
        service.macKeepsTunnelsProvider = { false }
        service.installMacLifecycleObserversIfNeeded(
            workspaceCenter: workspaceCenter,
            appCenter: appCenter
        )

        let binding = PalveniConnectBinding(
            controlURL: "https://connect.example.test",
            nodeID: "node-1",
            nodeName: "Home NAS",
            serviceID: "svc-1",
            serviceName: "Navidrome",
            scheme: "http"
        )
        await pool.setActive(true)
        await pool.markWarmedUpForTesting(binding)
        var isWarmed = await pool.isWarmedUpForTesting(binding)
        XCTAssertTrue(isWarmed)

        // Same-Wi-Fi wake: NWPathMonitor signature does not change, yet didWakeNotification must invalidate warmedUp.
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        isWarmed = await pool.isWarmedUpForTesting(binding)
        let afterWake = await pool.lifecycleSnapshotForTesting()
        XCTAssertFalse(isWarmed, "NSWorkspace.didWakeNotification must clear stale warmedUp tunnels")
        XCTAssertGreaterThanOrEqual(afterWake.networkChangedCount, 1)

        // App hide -> enters background & deactivates pool.
        appCenter.post(name: NSApplication.didHideNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(service.backgroundedAt)
        let afterHide = await pool.lifecycleSnapshotForTesting()
        XCTAssertFalse(afterHide.isActive)

        // App unhide -> returns to active & clears backgroundedAt.
        appCenter.post(name: NSApplication.didUnhideNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(service.backgroundedAt)
        let afterUnhide = await pool.lifecycleSnapshotForTesting()
        XCTAssertTrue(afterUnhide.isActive)

        // Hide then becomeActive directly -> also recovers active state.
        appCenter.post(name: NSApplication.didHideNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(service.backgroundedAt)
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(service.backgroundedAt)
        let afterBecomeActive = await pool.lifecycleSnapshotForTesting()
        XCTAssertTrue(afterBecomeActive.isActive)

        // Routine becomeActive while already visible must not wipe warmedUp tunnels.
        await pool.markWarmedUpForTesting(binding)
        appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(50))
        isWarmed = await pool.isWarmedUpForTesting(binding)
        XCTAssertTrue(isWarmed)
    }
}
