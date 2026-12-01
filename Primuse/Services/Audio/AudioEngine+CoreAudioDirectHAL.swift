import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import Foundation
import PrimuseKit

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

extension AudioEngine {
    /// True when macOS Core Audio Direct HAL is currently driving playback
    /// (bypassing `AVAudioEngine`, EQ, and ReplayGain).
    var isDirectHALActive: Bool {
        #if os(macOS)
        usesCoreAudioDirectBackend
        #else
        false
        #endif
    }

    /// Maximum PCM sample rate supported by the active output backend.
    /// Remains at the `AVAudioEngine` 384 kHz ceiling unless Core Audio Direct HAL
    /// is explicitly enabled on macOS.
    var activeMaximumPCMSampleRate: Double {
        #if os(macOS)
        (coreAudioDirectHALRequested && !coreAudioDirectSessionSuppressed)
            ? CoreAudioDirectOutputPolicy.maximumPCMSampleRate
            : DirectPCMOutputSampleRatePolicy.maximumSampleRate
        #else
        DirectPCMOutputSampleRatePolicy.maximumSampleRate
        #endif
    }

    /// Maximum sample rate (including DoP DSD carriers) supported by the active output backend.
    var activeMaximumSampleRate: Double {
        #if os(macOS)
        (coreAudioDirectHALRequested && !coreAudioDirectSessionSuppressed)
            ? CoreAudioDirectOutputPolicy.maximumDoPSampleRate
            : DirectPCMOutputSampleRatePolicy.maximumSampleRate
        #else
        DirectPCMOutputSampleRatePolicy.maximumSampleRate
        #endif
    }

    /// Builds the PCM format used by the DSP-free graph for a source sample
    /// rate. The channel count follows the active output route; unlike the
    /// sample rate it is not persisted on `Song`.
    func directPCMFormat(sampleRate: Double) -> AVAudioFormat? {
        guard sampleRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
              sampleRate <= activeMaximumPCMSampleRate else {
            return nil
        }
        let routeChannels = engine?.outputNode.inputFormat(forBus: 0).channelCount
            ?? outputFormat?.channelCount
            ?? 2
        return AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: max(1, routeChannels)
        )
    }

    func hardwareSupportsDoPCarrier(_ format: AVAudioFormat) -> Bool {
        #if os(macOS)
        let usesDirectHALForDoP = shouldUseCoreAudioDirectBackend(
            outputMode: .highFidelity,
            isDSDCarrier: true,
            directSourceFormat: format,
            wantsAirPlaySampleBuffer: false
        )
        guard let deviceID = effectiveOutputDeviceID,
              exclusiveOutputController.supportsDoPCarrier(
                  sampleRate: format.sampleRate,
                  channels: format.channelCount,
                  deviceID: deviceID,
                  requireNonMixable: usesDirectHALForDoP
              ) else { return false }
        #endif
        return DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: format.sampleRate,
            actualHardwareSampleRate: currentHardwareSampleRate,
            maximumSampleRate: activeMaximumSampleRate
        )
    }
}

#if os(macOS)
extension AudioEngine {
    // MARK: - Core Audio Direct HAL Backend Integration

    var isExclusiveOutputHeld: Bool {
        if case .exclusive = exclusiveOutputStatus { return true }
        return false
    }

    func coreAudioDirectHALHint(outputMode mode: AudioOutputMode, enabled: Bool) -> String {
        guard mode == .highFidelity else {
            return String(localized: "Requires High-Fidelity Direct output mode")
        }
        if enabled, let fallback = coreAudioDirectFallbackReason {
            return fallback
        }
        return String(localized: "coreaudio_direct_hal_desc")
    }

    func directBackendNeedsRebuild(
        outputMode mode: AudioOutputMode,
        isDSDCarrier dsd: Bool,
        directSourceFormat: AVAudioFormat?,
        wantsAirPlaySampleBuffer: Bool
    ) -> Bool {
        let wants = shouldUseCoreAudioDirectBackend(
            outputMode: mode,
            isDSDCarrier: dsd,
            directSourceFormat: directSourceFormat,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer
        )
        return usesCoreAudioDirectBackend != wants || coreAudioDirectHardwareFormatChanged
    }

    func tearDownCoreAudioDirectBackend() {
        coreAudioDirectBackend?.tearDown()
        coreAudioDirectBackend = nil
        usesCoreAudioDirectBackend = false
    }

    func clearCoreAudioDirectFallback() {
        coreAudioDirectSessionSuppressed = false
        coreAudioDirectFallbackReason = nil
    }

    func setUpCoreAudioDirectBackendIfNeeded() throws -> Bool {
        guard shouldUseCoreAudioDirectBackend(
            outputMode: outputMode,
            isDSDCarrier: usesDSDCarrier,
            directSourceFormat: directSourceFormat,
            wantsAirPlaySampleBuffer: false
        ), let created = try makeCoreAudioDirectBackend(directSourceFormat: directSourceFormat) else {
            return false
        }
        coreAudioDirectBackend = created.backend
        usesCoreAudioDirectBackend = true
        nodeRegistry.attachDirectBackend(created.backend)
        outputFormat = created.format
        configuredHardwareOutput = (created.backend.deviceID, created.format, created.backend.sampleRate)
        primaryProgramVolume = 1
        spatialAudioEnabled = false
        spatialHeadTrackingEnabled = false
        isSetUp = true
        applyVolumeToCoreAudioDirectBackend()
        plog("🎧 Core Audio Direct HAL ready \(created.backend.diagnosticSummary())")
        notifyMusicHapticsLifecycle(.graphReady)
        return true
    }

    var directBackendClockSample: (sampleTime: Int64, sampleRate: Double)? {
        guard usesCoreAudioDirectBackend, !playbackClockReadsSuspended else { return nil }
        return coreAudioDirectBackend?.renderedClockSample()
    }

    func shouldUseCoreAudioDirectBackend(
        outputMode mode: AudioOutputMode,
        isDSDCarrier dsd: Bool,
        directSourceFormat: AVAudioFormat?,
        wantsAirPlaySampleBuffer: Bool
    ) -> Bool {
        guard coreAudioDirectHALRequested, !coreAudioDirectSessionSuppressed else { return false }
        guard let deviceID = resolvedCoreAudioDirectDeviceID else { return false }
        let targetRate = directSourceFormat?.sampleRate ?? Self.nominalSampleRate(deviceID: deviceID)
        return CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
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
        if coreAudioDirectBackend?.play() == true {
            coreAudioDirectFallbackReason = nil
            return true
        }
        return fallbackFromCoreAudioDirectOnStartFailure()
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
    ) throws -> (backend: CoreAudioDirectOutputBackend, format: AVAudioFormat)? {
        if let factory = makeCoreAudioDirectBackendOverride {
            do {
                let created = try factory(directSourceFormat, usesDSDCarrier)
                coreAudioDirectFallbackReason = nil
                return created
            } catch {
                return try handleCoreAudioDirectSetupFailure(error, targetRate: directSourceFormat?.sampleRate ?? 0)
            }
        }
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
            coreAudioDirectFallbackReason = nil
            return (backend, format)
        } catch {
            return try handleCoreAudioDirectSetupFailure(error, targetRate: targetRate)
        }
    }

    private func handleCoreAudioDirectSetupFailure(
        _ error: Error,
        targetRate: Double
    ) throws -> (backend: CoreAudioDirectOutputBackend, format: AVAudioFormat)? {
        plog("⚠️ Core Audio Direct HAL setup rejected sr=\(Int(targetRate)): \(error.localizedDescription); falling back to standard output")
        // Restore mixable physical format if non-mixable Integer Mode was set, so AVAudioEngine can open cleanly.
        exclusiveOutputController.restorePhysicalFormats()
        if usesDSDCarrier {
            // DoP requires a non-mixable integer path >= 24-bit; refuse DoP so playback falls back to PCM.
            coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_dop")
            throw error
        }
        coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_setup")
        return nil
    }

    /// Tears down a Direct HAL backend that failed to start or errored mid-stream,
    /// restores mixable hardware formats, suppresses Direct HAL for the active route,
    /// rebuilds on `AVAudioEngine` when possible, and notifies the player to continue.
    private func fallbackFromCoreAudioDirectOnStartFailure() -> Bool {
        let reason = String(localized: "coreaudio_direct_hal_fallback_runtime")
        plog("⚠️ Core Audio Direct HAL failed to start; falling back to AVAudioEngine")
        let previousMode = outputMode
        let previousFormat = directSourceFormat
        let previousDSD = usesDSDCarrier
        let previousDirectRate = previousFormat?.sampleRate ?? coreAudioDirectBackend?.sampleRate ?? 0
        coreAudioDirectSessionSuppressed = true
        coreAudioDirectFallbackReason = reason
        tearDownGraph()
        exclusiveOutputController.restorePhysicalFormats()
        if let onCoreAudioDirectFallback {
            onCoreAudioDirectFallback(reason)
            return false
        }
        guard !previousDSD,
              previousDirectRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate else {
            return false
        }
        do {
            try configure(outputMode: previousMode, directSourceFormat: previousFormat)
            try start()
            return play()
        } catch {
            plog("⚠️ AVAudioEngine fallback start after Direct HAL failure failed: \(error.localizedDescription)")
            return false
        }
    }

    func applyVolumeToCoreAudioDirectBackend() {
        guard let backend = coreAudioDirectBackend else { return }
        backend.setVolume(usesDSDCarrier ? 1 : userVolume)
    }

    var coreAudioDirectHardwareFormatChanged: Bool {
        guard usesCoreAudioDirectBackend, let backend = coreAudioDirectBackend else { return false }
        guard backend.deviceID != AudioDeviceID(kAudioObjectUnknown) else { return false }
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
        if reason == "deviceDisconnected" {
            coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_runtime")
            exclusiveOutputController.restorePhysicalFormats()
        }
        markHardwareConfigurationChanged()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
    }
}
#endif
