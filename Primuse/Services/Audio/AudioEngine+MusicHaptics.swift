import AVFoundation
import Foundation
#if os(macOS)
import CoreAudio
import PrimuseKit
#endif

/// Common scheduling interface shared by non-AVAudioEngine direct backends
/// (`AirPlaySampleBufferBackend` and macOS `CoreAudioDirectOutputBackend`).
protocol DirectAudioOutputBackend: AnyObject, Sendable {
    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    )
}

/// Lifecycle events emitted by `AudioEngine` so `MusicHapticsEngine` stays locked to
/// local playback transitions without polling.
enum AudioEngineHapticsEvent: Sendable {
    case graphReady
    case graphTeardown
    case started
    case paused
    case discontinuity
    case rateChanged
}

extension AudioEngine {
    /// Dedicated tap node for iOS Music Haptics.
    ///
    /// In `.effects` mode this returns a unity-gain post-varispeed mixer node right before
    /// `mainMixerNode`, so Music Haptics receives EQ/effects/varispeed-processed audio with
    /// zero tap conflict against `AudioVisualizerService` (`mainMixerNode`) or karaoke recording
    /// (`timePitchProcessor.spectralNode`). The mixer is only in the graph while Music Haptics
    /// is turned on (`graphIncludesHapticsTap`); listeners who never turn it on keep the old graph.
    ///
    /// High-fidelity direct bypass avoids inserting any mixer; DoP carriers are never analyzed.
    var hapticsTapNode: AVAudioNode? {
        #if os(iOS)
        if outputMode == .effects {
            return hapticsTapMixer
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Underlying `AVAudioEngine` for installing/removing the haptics tap.
    var engineForMusicHaptics: AVAudioEngine? {
        engine
    }

    func notifyMusicHapticsLifecycle(_ event: AudioEngineHapticsEvent) {
        onMusicHapticsLifecycleEvent?(event)
    }

    // MARK: - Exception-Safe Graph Connections

    static func connect(
        _ source: AVAudioNode,
        to destination: AVAudioNode,
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodes(engine, source, destination, format, &error) else {
            throw connectFailure(source, "\(type(of: destination))", format: format, error: error)
        }
    }

    static func connect(
        _ source: AVAudioNode,
        fromBus sourceBus: AVAudioNodeBus,
        to destination: AVAudioNode,
        toBus destinationBus: AVAudioNodeBus,
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodeBuses(engine, source, sourceBus, destination, destinationBus, format, &error) else {
            throw connectFailure(source, "\(type(of: destination))#\(destinationBus)", format: format, error: error)
        }
    }

    static func connect(
        _ source: AVAudioNode,
        to destinations: [AVAudioConnectionPoint],
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodeToPoints(engine, source, destinations, format, &error) else {
            let names = destinations.map { $0.node.map { "\(type(of: $0))" } ?? "nil" }.joined(separator: ", ")
            throw connectFailure(source, "[\(names)]", format: format, error: error)
        }
    }

    private static func connectFailure(
        _ source: AVAudioNode,
        _ destination: String,
        format: AVAudioFormat?,
        error: NSError?
    ) -> Error {
        let description = format.map { "sr\($0.sampleRate)/ch\($0.channelCount)/\($0.commonFormat.rawValue)" } ?? "nil"
        plog("⚠️ AudioEngine connect \(type(of: source)) → \(destination) failed for \(description): \(error?.localizedDescription ?? "unknown")")
        return error ?? NSError(domain: "PrimuseAudioEngine", code: 1)
    }

    #if os(macOS)
    // MARK: - Core Audio Direct HAL Backend Integration

    var isExclusiveOutputHeld: Bool {
        if case .exclusive = exclusiveOutputStatus { return true }
        return false
    }

    func shouldUseCoreAudioDirectBackend(
        outputMode mode: AudioOutputMode,
        isDSDCarrier dsd: Bool,
        directSourceFormat: AVAudioFormat?,
        wantsAirPlaySampleBuffer: Bool
    ) -> Bool {
        guard let deviceID = resolvedCoreAudioDirectDeviceID else { return false }
        let targetRate = directSourceFormat?.sampleRate ?? Self.nominalSampleRate(deviceID: deviceID)
        return CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: mode == .highFidelity,
            isExclusiveOutputHeld: isExclusiveOutputHeld,
            usesAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            isSystemManagedWireless: Self.isSystemManagedWirelessOutput(deviceID: deviceID),
            targetSampleRate: targetRate,
            isDSDCarrier: dsd
        )
    }

    func playCoreAudioDirectBackend() -> Bool {
        claimExclusiveOutputIfRequested()
        applyVolumeToCoreAudioDirectBackend()
        return coreAudioDirectBackend?.play() ?? false
    }

    func pauseCoreAudioDirectBackend(releasingHardware: Bool) {
        coreAudioDirectBackend?.pause()
        if releasingHardware { scheduleExclusiveOutputIdleRelease() }
    }

    func stopCoreAudioDirectBackend() {
        coreAudioDirectBackend?.stopAndFlush()
        scheduleExclusiveOutputIdleRelease()
    }

    func makeCoreAudioDirectBackend(
        directSourceFormat: AVAudioFormat?
    ) -> (backend: CoreAudioDirectOutputBackend, format: AVAudioFormat)? {
        guard let deviceID = resolvedCoreAudioDirectDeviceID else { return nil }
        let targetRate = directSourceFormat?.sampleRate ?? Self.nominalSampleRate(deviceID: deviceID)
        let channels = directSourceFormat?.channelCount ?? 2
        do {
            let backend = try CoreAudioDirectOutputBackend(
                deviceID: deviceID,
                sampleRate: targetRate,
                channelCount: channels,
                isDSDCarrier: usesDSDCarrier,
                onNeedsRecovery: { [weak self] reason in
                    Task { @MainActor [weak self] in
                        self?.handleCoreAudioDirectRecovery(reason: reason)
                    }
                }
            )
            guard let format = AVAudioFormat(
                standardFormatWithSampleRate: backend.sampleRate,
                channels: backend.channelCount
            ) else {
                backend.tearDown()
                return nil
            }
            return (backend, format)
        } catch {
            plog("⚠️ Core Audio Direct HAL setup rejected device=\(deviceID) sr=\(Int(targetRate)): \(error.localizedDescription); falling back to AVAudioEngine")
            // Restore mixable physical format if non-mixable Integer Mode was set, so AVAudioEngine can open cleanly.
            exclusiveOutputController.restorePhysicalFormats()
            return nil
        }
    }

    func applyVolumeToCoreAudioDirectBackend() {
        guard let backend = coreAudioDirectBackend else { return }
        backend.setVolume(usesDSDCarrier ? 1 : userVolume)
    }

    var coreAudioDirectHardwareFormatChanged: Bool {
        guard usesCoreAudioDirectBackend, let backend = coreAudioDirectBackend else { return false }
        guard let virtualASBD = ExclusiveOutputDeviceController.streamVirtualFormat(streamID: backend.streamID),
              let liveFormat = CoreAudioHardwareSampleFormat(asbd: virtualASBD) else { return true }
        return liveFormat != backend.hardwareFormat || abs(virtualASBD.mSampleRate - backend.sampleRate) >= 1
    }

    func handleCoreAudioDirectRecovery(reason: String) {
        guard usesCoreAudioDirectBackend else { return }
        if reason != "deviceDisconnected", !coreAudioDirectHardwareFormatChanged {
            refreshObservedOutputSampleRate()
            return
        }
        plog("🔧 Core Audio Direct HAL hardware change (\(reason))")
        markHardwareConfigurationChanged()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
    }
    #endif

    // MARK: - DLNA Background Keep-Alive

    func startSilenceKeepAlive() {
        #if os(macOS)
        return
        #else
        guard keepAlivePlayerNode == nil else { return }
        let keepAliveEngine: AVAudioEngine
        let mainMixer: AVAudioMixerNode
        if outputMode == .effects {
            do { try setUp() } catch {
                plog("⚠️ AudioEngine keepAlive setUp failed: \(error.localizedDescription)")
                return
            }
            guard let engine else { return }
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
        } else {
            let engine = AVAudioEngine()
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
            standaloneKeepAliveEngine = engine
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            ?? mainMixer.outputFormat(forBus: 0)
        let frames: AVAudioFrameCount = 4_800
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames

        let amplitude: Float = 1.0 / 32_768
        if let channelData = buffer.floatChannelData {
            for ch in 0..<Int(format.channelCount) {
                for i in 0..<Int(frames) {
                    channelData[ch][i] = (i % 2 == 0) ? amplitude : -amplitude
                }
            }
        }

        let node = AVAudioPlayerNode()
        keepAliveEngine.attach(node)
        do {
            try Self.connect(node, to: mainMixer, format: format, in: keepAliveEngine)
        } catch {
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        node.volume = 0.001

        if !keepAliveEngine.isRunning {
            do { try keepAliveEngine.start() } catch {
                plog("⚠️ AudioEngine keepAlive engine.start failed: \(error.localizedDescription)")
                keepAliveEngine.detach(node)
                standaloneKeepAliveEngine = nil
                return
            }
        }

        node.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        guard startPlayerNode(node) else {
            plog("⚠️ AudioEngine keepAlive node start rejected")
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        keepAlivePlayerNode = node
        keepAliveBuffer = buffer
        plog("🛡 AudioEngine silence keepAlive ON")
        #endif
    }

    func stopSilenceKeepAlive() {
        guard let node = keepAlivePlayerNode else { return }
        node.stop()
        if let standaloneKeepAliveEngine {
            standaloneKeepAliveEngine.stop()
            standaloneKeepAliveEngine.detach(node)
            self.standaloneKeepAliveEngine = nil
        } else {
            engine?.detach(node)
        }
        keepAlivePlayerNode = nil
        keepAliveBuffer = nil
        plog("🛡 AudioEngine silence keepAlive OFF")
    }
}
