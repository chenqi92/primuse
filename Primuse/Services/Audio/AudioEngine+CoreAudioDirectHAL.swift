import AVFoundation
#if os(macOS)
import AppKit
import CoreAudio
import Synchronization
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
    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    )
}

extension DirectAudioOutputBackend {
    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    ) {
        enqueue(buffer: buffer, startFrame: startFrame, endFrame: endFrame, completionHandler: completionHandler)
    }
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

    /// Consumes a pending Direct HAL start-failure fallback that requires
    /// reconfiguring / re-decoding (DoP or `> 384 kHz` PCM) on the caller's path.
    func consumePendingCoreAudioDirectReconfigure() -> Bool {
        #if os(macOS)
        guard pendingCoreAudioDirectReconfigure else { return false }
        pendingCoreAudioDirectReconfigure = false
        return true
        #else
        false
        #endif
    }

    /// Maximum PCM sample rate supported by the active output backend.
    /// Remains at the `AVAudioEngine` 384 kHz ceiling unless Core Audio Direct HAL
    /// is explicitly enabled on macOS.
    var activeMaximumPCMSampleRate: Double {
        activeMaximumPCMSampleRate(hasDirectDSPProcessing: false)
    }

    func activeMaximumPCMSampleRate(hasDirectDSPProcessing: Bool) -> Double {
        guard !hasDirectDSPProcessing else {
            return DirectPCMOutputSampleRatePolicy.maximumSampleRate
        }
        #if os(macOS)
        return (coreAudioDirectHALRequested && !coreAudioDirectSessionSuppressed)
            ? CoreAudioDirectOutputPolicy.maximumPCMSampleRate
            : DirectPCMOutputSampleRatePolicy.maximumSampleRate
        #else
        return DirectPCMOutputSampleRatePolicy.maximumSampleRate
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
    func directPCMFormat(sampleRate: Double, maximumSampleRate: Double? = nil) -> AVAudioFormat? {
        let maxRate = maximumSampleRate ?? activeMaximumPCMSampleRate
        guard sampleRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
              sampleRate <= maxRate else {
            return nil
        }
        let routeChannels = engine?.outputNode.inputFormat(forBus: 0).channelCount
            ?? outputFormat?.channelCount
            ?? 2
        return AVAudioFormat.standardFloatPCM(
            sampleRate: sampleRate,
            channels: max(1, routeChannels)
        )
    }

    func matchesActiveGraphToken(_ graph: AudioEngineGraphToken) -> Bool {
        usesAirPlaySampleBufferBackend || (engine != nil && engineGraphToken == graph)
    }

    func dopRouteRejectionReason() -> DSDDoPFallbackReason? {
        if hardwareSupportsDoPCarrierOverride != nil { return nil }
        #if os(iOS)
        let sessionManager = AudioSessionManager.shared
        return DSDOutputProbePolicy.routeRejectionReason(
            isBuiltInOutput: sessionManager.outputRouteIsBuiltIn,
            isSystemManagedWirelessOutput: sessionManager.outputRouteIsSystemManagedWireless,
            isSharedOrCaptureSession: sessionManager.isSharedOrCaptureSessionActive
        )
        #elseif os(macOS)
        guard let deviceID = effectiveOutputDeviceID else { return .carrierFormatRejected }
        return isSystemManagedWirelessOutput(forDeviceID: deviceID) ? .incompatibleRoute : nil
        #else
        return nil
        #endif
    }

    func hardwareSupportsDoPCarrier(_ format: AVAudioFormat) -> Bool {
        if let override = hardwareSupportsDoPCarrierOverride { return override(format) }
        if dopRouteRejectionReason() != nil { return false }
        #if os(iOS)
        let outChannels = AVAudioSession.sharedInstance().outputNumberOfChannels
        if outChannels > 0, UInt32(outChannels) != format.channelCount {
            return false
        }
        #elseif os(macOS)
        let usesDirectHALForDoP = shouldUseCoreAudioDirectBackend(
            outputMode: .highFidelity,
            isDSDCarrier: true,
            directSourceFormat: format,
            wantsAirPlaySampleBuffer: false,
            hasDirectDSPProcessing: false
        )
        guard let deviceID = effectiveOutputDeviceID,
              exclusiveOutputController.supportsDoPCarrier(
                  sampleRate: format.sampleRate,
                  channels: format.channelCount,
                  deviceID: deviceID,
                  requireNonMixable: usesDirectHALForDoP
              ) else {
            if usesDirectHALForDoP {
                coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_dop")
            }
            return false
        }
        #endif
        return DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: format.sampleRate,
            actualHardwareSampleRate: currentHardwareSampleRate,
            maximumSampleRate: activeMaximumSampleRate
        )
    }
}

#if os(macOS)
typealias CoreAudioDirectBackendFactory = @MainActor (AVAudioFormat?, Bool) throws -> (
    backend: CoreAudioDirectOutputBackend, format: AVAudioFormat
)

private nonisolated final class DirectHALFallbackOnceCompletion: @unchecked Sendable {
    private let fired = Atomic<Bool>(false)
    private let callbackType: AVAudioPlayerNodeCompletionCallbackType
    private let handler: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void

    init(
        callbackType: AVAudioPlayerNodeCompletionCallbackType,
        handler: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    ) {
        self.callbackType = callbackType
        self.handler = handler
    }

    func fire(_ deliveredType: AVAudioPlayerNodeCompletionCallbackType? = nil) {
        guard !fired.exchange(true, ordering: .acquiringAndReleasing) else { return }
        handler(deliveredType ?? callbackType)
    }
}

final class CoreAudioDirectWakeObserver {
    private let token: NSObjectProtocol

    init(handler: @escaping @Sendable () -> Void) {
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            handler()
        }
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
}

struct CoreAudioDirectSleepState {
    enum Phase: Equatable {
        case awake
        case sleeping
        case wakeRecoveryPosted
    }

    var phase: Phase = .awake
    var wakeObserver: CoreAudioDirectWakeObserver?

    mutating func reset() {
        phase = .awake
        wakeObserver = nil
    }
}

extension AudioEngine {
    // MARK: - Core Audio Direct HAL Backend Integration

    var isExclusiveOutputHeld: Bool {
        if case .exclusive = exclusiveOutputStatus { return true }
        return false
    }

    var hasActiveExclusiveOutputState: Bool {
        exclusiveOutputController.heldDeviceID != nil
            || exclusiveOutputStatus != .inactive
            || exclusiveSessionDeviceID != nil
            || exclusiveOutputController.hasFormatOverride
    }

    func ownsCoreAudioDirectConfigurationChange(from graph: AudioEngineGraphToken?) -> Bool {
        guard graph == nil else { return false }
        if coreAudioDirectSleepState.phase == .sleeping { return false }
        return usesCoreAudioDirectBackend || coreAudioDirectSleepState.phase == .wakeRecoveryPosted
    }

    func clearCoreAudioDirectSleepState() {
        coreAudioDirectSleepState.reset()
    }

    func stopCoreAudioDirectOnEngineStop() {
        clearCoreAudioDirectSleepState()
        coreAudioDirectBackend?.stopAndFlush()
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
        wantsAirPlaySampleBuffer: Bool,
        hasDirectDSPProcessing: Bool
    ) -> Bool {
        let wants = shouldUseCoreAudioDirectBackend(
            outputMode: mode,
            isDSDCarrier: dsd,
            directSourceFormat: directSourceFormat,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            hasDirectDSPProcessing: hasDirectDSPProcessing
        )
        return usesCoreAudioDirectBackend != wants || coreAudioDirectHardwareFormatChanged
    }

    func tearDownCoreAudioDirectBackend() {
        clearCoreAudioDirectSleepState()
        coreAudioDirectBackend?.tearDown()
        coreAudioDirectBackend = nil
        usesCoreAudioDirectBackend = false
    }

    /// Stops DMA, destroys the IOProc, detaches HAL property listeners, and
    /// transitions `AudioEngine` out of active Direct HAL playback BEFORE any
    /// physical format restoration or Hog Mode release touches the device.
    func tearDownCoreAudioDirectBackendForHardwareTransition() {
        guard usesCoreAudioDirectBackend || coreAudioDirectBackend != nil else { return }
        cancelTransportFade(restoreVolume: false)
        playbackClockReadsSuspended = true
        nodeRegistry.resetTimeline(for: .primary)
        nodeRegistry.attachDirectBackend(nil)
        let backend = coreAudioDirectBackend
        coreAudioDirectBackend = nil
        usesCoreAudioDirectBackend = false
        configuredHardwareOutput = nil
        outputFormat = nil
        isSetUp = false
        isPlaying = false
        backend?.tearDown()
    }

    func clearCoreAudioDirectFallback() {
        coreAudioDirectSessionSuppressed = false
        coreAudioDirectFallbackReason = nil
        pendingCoreAudioDirectReconfigure = false
    }

    func handleCoreAudioDirectHALRequestedChanged() {
        clearCoreAudioDirectFallback()
        guard !coreAudioDirectHALRequested else { return }
        let hadActiveDirectHAL = usesCoreAudioDirectBackend || coreAudioDirectBackend != nil
        if hadActiveDirectHAL {
            tearDownCoreAudioDirectBackendForHardwareTransition()
        }
        let mustRestore = exclusiveOutputController.hasNonMixableOverride
            || exclusiveOutputController.hasSampleRateOverride
        if mustRestore {
            exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: true)
        }
        if hadActiveDirectHAL || mustRestore {
            markHardwareConfigurationChanged()
        }
    }

    var hasPendingDirectHALHardwareCleanup: Bool {
        exclusiveOutputController.hasNonMixableOverride
            || exclusiveOutputController.hasSampleRateOverride
            || (usesCoreAudioDirectBackend && coreAudioDirectBackend?.isIOProcStarted == true)
    }

    func recordDirectHALSampleRateOverrideIfNeeded(
        deviceID: AudioDeviceID,
        original: Double,
        applied: Double
    ) {
        guard coreAudioDirectHALRequested
                || applied > DirectPCMOutputSampleRatePolicy.maximumSampleRate else { return }
        exclusiveOutputController.recordNominalSampleRateOverride(
            deviceID: deviceID,
            original: original,
            applied: applied
        )
    }

    /// Tears down any active Direct HAL IOProc/DMA (or stops an idle DoP IOProc)
    /// and restores non-mixable physical formats and high sample rates BEFORE
    /// Hog Mode is released, so hardware writes never race a live DMA stream and
    /// other apps can use the device immediately.
    @discardableResult
    func restoreCoreAudioDirectStateBeforeExclusiveRelease(restoringFormats: Bool) -> Bool {
        let mustRestore = exclusiveOutputController.hasNonMixableOverride
            || exclusiveOutputController.hasSampleRateOverride
        let hasDirectHAL = usesCoreAudioDirectBackend || coreAudioDirectBackend != nil
        let shouldTearDownDirectHAL = hasDirectHAL
            && (restoringFormats || mustRestore || coreAudioDirectBackend?.isPlaying == true)
        if shouldTearDownDirectHAL {
            tearDownCoreAudioDirectBackendForHardwareTransition()
        } else {
            coreAudioDirectBackend?.stopDeviceIfIdle()
        }
        guard restoringFormats || mustRestore else {
            if shouldTearDownDirectHAL { markHardwareConfigurationChanged() }
            return false
        }
        let didRestore = exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: mustRestore)
        if shouldTearDownDirectHAL || (!restoringFormats && (didRestore || mustRestore)) {
            markHardwareConfigurationChanged()
        }
        return didRestore || mustRestore
    }

    func restoreCoreAudioDirectTransportFadeIfNeeded(restoreVolume: Bool) {
        if restoreVolume {
            coreAudioDirectBackend?.setTransportFadeGain(1.0, snapRenderedGain: !isActuallyPlaying)
        }
    }

    func setUpCoreAudioDirectBackendIfNeeded() throws -> Bool {
        clearCoreAudioDirectSleepState()
        let hasDirectDSPProcessing = (directProcessorRequested && !usesDSDCarrier)
            || canInsertDirectToneNode(
                outputMode: outputMode,
                isDSDCarrier: usesDSDCarrier,
                format: directSourceFormat
            )
        guard shouldUseCoreAudioDirectBackend(
            outputMode: outputMode,
            isDSDCarrier: usesDSDCarrier,
            directSourceFormat: directSourceFormat,
            wantsAirPlaySampleBuffer: false,
            hasDirectDSPProcessing: hasDirectDSPProcessing
        ), let created = try makeCoreAudioDirectBackend(directSourceFormat: directSourceFormat) else {
            // Never allow AVAudioEngine to open on a leftover non-mixable physical format.
            if exclusiveOutputController.hasNonMixableOverride {
                exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: false)
            }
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

    func directHALBypassesDirectDSP(
        outputMode mode: AudioOutputMode,
        directHALEnabled: Bool,
        targetSampleRate: Double? = nil,
        wantsAirPlaySampleBuffer: Bool = false,
        isDSDCarrier: Bool = false
    ) -> Bool {
        guard directHALEnabled, !coreAudioDirectSessionSuppressed else { return false }
        guard let deviceID = resolvedCoreAudioDirectDeviceID else { return false }
        let rate = targetSampleRate
            ?? directSourceFormat?.sampleRate
            ?? outputFormat?.sampleRate
            ?? nominalSampleRate(forDeviceID: deviceID)
        return CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: mode == .highFidelity,
            isExclusiveOutputHeld: isExclusiveOutputHeld,
            usesAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            isSystemManagedWireless: isSystemManagedWirelessOutput(forDeviceID: deviceID),
            targetSampleRate: rate,
            isDSDCarrier: isDSDCarrier
        )
    }

    func shouldUseCoreAudioDirectBackend(
        outputMode mode: AudioOutputMode,
        isDSDCarrier dsd: Bool,
        directSourceFormat: AVAudioFormat?,
        wantsAirPlaySampleBuffer: Bool,
        hasDirectDSPProcessing: Bool
    ) -> Bool {
        guard coreAudioDirectHALRequested, !coreAudioDirectSessionSuppressed else { return false }
        guard let deviceID = resolvedCoreAudioDirectDeviceID else { return false }
        let targetRate = directSourceFormat?.sampleRate ?? nominalSampleRate(forDeviceID: deviceID)
        return CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: mode == .highFidelity,
            isExclusiveOutputHeld: isExclusiveOutputHeld,
            usesAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            isSystemManagedWireless: isSystemManagedWirelessOutput(forDeviceID: deviceID),
            targetSampleRate: targetRate,
            isDSDCarrier: dsd,
            hasDirectDSPProcessing: hasDirectDSPProcessing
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

    /// Smooth pause fade for non-DoP Core Audio Direct HAL streams, using per-sample
    /// linear gain ramping + 1-LSB TPDF dither in `CoreAudioDirectOutputBackend`.
    func pauseCoreAudioDirectWithFade() {
        guard !usesDSDCarrier, isActuallyPlaying, let backend = coreAudioDirectBackend else {
            pause()
            return
        }
        let targetGain = transportFadeRestoreVolume ?? backend.currentTransportFadeGain
        let startGain = backend.currentTransportFadeGain
        cancelTransportFade(restoreVolume: false)
        transportFadeRestoreVolume = targetGain
        transportFadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 1...Self.transportFadeStepCount {
                do {
                    try await Task.sleep(for: Self.transportFadeStepDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let progress = Float(step) / Float(Self.transportFadeStepCount)
                self.coreAudioDirectBackend?.setTransportFadeGain(startGain * Self.fadeOutGain(at: progress))
            }
            guard !Task.isCancelled else { return }
            self.pauseImmediately()
            self.coreAudioDirectBackend?.setTransportFadeGain(
                self.transportFadeRestoreVolume ?? targetGain,
                snapRenderedGain: true
            )
            self.transportFadeRestoreVolume = nil
            self.transportFadeTask = nil
        }
    }

    /// Smooth resume fade for non-DoP Core Audio Direct HAL streams.
    @discardableResult
    func resumeCoreAudioDirectWithFade() -> Bool {
        guard !usesDSDCarrier, let backend = coreAudioDirectBackend else {
            return resume()
        }
        let wasPlaying = isActuallyPlaying
        let currentGain = backend.currentTransportFadeGain
        let targetGain = transportFadeRestoreVolume ?? 1.0
        cancelTransportFade(restoreVolume: false)
        let startGain: Float = wasPlaying ? currentGain : 0
        backend.setTransportFadeGain(startGain, snapRenderedGain: !wasPlaying)

        guard resumeImmediately() else {
            coreAudioDirectBackend?.setTransportFadeGain(targetGain, snapRenderedGain: true)
            return false
        }
        // If `resumeImmediately()` synchronously fell back to `AVAudioEngine`,
        // playback is already running on `playerNode` at program volume.
        guard usesCoreAudioDirectBackend, coreAudioDirectBackend != nil else {
            return true
        }

        transportFadeRestoreVolume = targetGain
        transportFadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 1...Self.transportFadeStepCount {
                do {
                    try await Task.sleep(for: Self.transportFadeStepDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let progress = Float(step) / Float(Self.transportFadeStepCount)
                let liveTarget = self.transportFadeRestoreVolume ?? targetGain
                let gain = startGain + (liveTarget - startGain) * Self.fadeInGain(at: progress)
                self.coreAudioDirectBackend?.setTransportFadeGain(gain)
            }
            guard !Task.isCancelled else { return }
            self.coreAudioDirectBackend?.setTransportFadeGain(self.transportFadeRestoreVolume ?? targetGain)
            self.transportFadeRestoreVolume = nil
            self.transportFadeTask = nil
        }
        return true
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
        let targetRate = directSourceFormat?.sampleRate ?? nominalSampleRate(forDeviceID: deviceID)
        let channels = directSourceFormat?.channelCount ?? 2
        do {
            let backend = try CoreAudioDirectOutputBackend(
                deviceID: deviceID,
                sampleRate: targetRate,
                channelCount: channels,
                isDSDCarrier: usesDSDCarrier,
                onNeedsRecovery: { [weak self] reason in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.handleCoreAudioDirectRecovery(reason: reason)
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            self?.handleCoreAudioDirectRecovery(reason: reason)
                        }
                    }
                }
            )
            guard let format = AVAudioFormat.standardFloatPCM(
                sampleRate: backend.sampleRate,
                channels: backend.channelCount
            ) else {
                backend.tearDown()
                throw NSError(
                    domain: "PrimuseCoreAudioDirectHAL",
                    code: -1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Unsupported Direct HAL channel count \(backend.channelCount) at \(Int(backend.sampleRate)) Hz"
                    ]
                )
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
        if !CoreAudioDirectOutputPolicy.shouldSuppressSessionOnFailure(isDSDCarrier: usesDSDCarrier) {
            plog("⚠️ Core Audio Direct HAL DoP setup rejected sr=\(Int(targetRate)): \(error.localizedDescription); falling back to PCM for current track without suppressing Direct HAL for PCM")
            // DoP requires a non-mixable integer path >= 24-bit; refuse DoP for this track only
            // while keeping Direct HAL active for subsequent PCM (or DSD-to-PCM) playback.
            if exclusiveOutputController.hasNonMixableOverride {
                exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: false)
            }
            coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_dop")
            throw error
        }
        plog("⚠️ Core Audio Direct HAL setup rejected sr=\(Int(targetRate)): \(error.localizedDescription); suppressing HAL for active route and falling back to standard output")
        coreAudioDirectSessionSuppressed = true
        // Restore mixable physical format and original sample rate so AVAudioEngine can open cleanly.
        exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: true)
        coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_setup")
        return nil
    }

    /// Tears down a Direct HAL backend that failed to start, restores mixable hardware
    /// formats and sample rate, suppresses Direct HAL for the active route (for non-DoP
    /// failures), and either synchronously rebuilds and starts `AVAudioEngine` with the
    /// queued buffers (single `true` outcome) or flags `pendingCoreAudioDirectReconfigure`
    /// when re-decoding at `<= 384 kHz` / PCM is required (single `false` outcome).
    private func fallbackFromCoreAudioDirectOnStartFailure() -> Bool {
        let previousMode = outputMode
        let previousFormat = directSourceFormat ?? outputFormat
        let previousDSD = usesDSDCarrier
        let reason = String(localized: previousDSD
            ? "coreaudio_direct_hal_fallback_dop"
            : "coreaudio_direct_hal_fallback_runtime")
        plog("⚠️ Core Audio Direct HAL failed to start; falling back to AVAudioEngine")
        let previousDirectProcessor = directProcessorRequested
        let previousDirectRate = previousFormat?.sampleRate ?? coreAudioDirectBackend?.sampleRate ?? 0
        let renderedBeforeFailure = coreAudioDirectBackend?.renderedFrameCount ?? 0
        let savedSampleTimeOffset = sampleTimeOffset
        let savedTimelineOrigin = timelineOrigin
        let savedProgramVolume = primaryProgramVolume
        let pendingBuffers = coreAudioDirectBackend?.drainUnplayedBuffersForFallback() ?? []

        if CoreAudioDirectOutputPolicy.shouldSuppressSessionOnFailure(isDSDCarrier: previousDSD) {
            coreAudioDirectSessionSuppressed = true
        }
        coreAudioDirectFallbackReason = reason
        pendingCoreAudioDirectReconfigure = false
        tearDownGraph()
        exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: !previousDSD)

        guard !previousDSD,
              previousDirectRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate else {
            // DoP or >384 kHz PCM cannot run on AVAudioEngine without re-decoding at <= 384 kHz PCM.
            for entry in pendingBuffers {
                entry.completion?(entry.callbackType)
            }
            pendingCoreAudioDirectReconfigure = true
            return false
        }

        let guardedBuffers: [(buffer: AVAudioPCMBuffer, callbackType: AVAudioPlayerNodeCompletionCallbackType, once: DirectHALFallbackOnceCompletion?)] =
            pendingBuffers.map { entry in
                let once = entry.completion.map { DirectHALFallbackOnceCompletion(callbackType: entry.callbackType, handler: $0) }
                return (entry.buffer, entry.callbackType, once)
            }

        do {
            try configure(
                outputMode: previousMode,
                directSourceFormat: previousFormat,
                isDSDCarrier: false,
                includeDirectProcessor: previousDirectProcessor
            )
            applyProgramVolume(savedProgramVolume)
            if renderedBeforeFailure > 0, previousDirectRate > 0 {
                timelineOrigin = savedTimelineOrigin + Double(renderedBeforeFailure - savedSampleTimeOffset) / previousDirectRate
                sampleTimeOffset = 0
            } else {
                timelineOrigin = savedTimelineOrigin
                sampleTimeOffset = savedSampleTimeOffset
            }
            for entry in guardedBuffers {
                if let once = entry.once {
                    scheduleBuffer(
                        entry.buffer,
                        completionCallbackType: entry.callbackType,
                        completionHandler: { type in once.fire(type) }
                    )
                } else {
                    scheduleBuffer(entry.buffer)
                }
            }
            try start()
            return play()
        } catch {
            plog("⚠️ AVAudioEngine fallback start after Direct HAL failure failed: \(error.localizedDescription)")
            tearDownGraph()
            for entry in guardedBuffers {
                entry.once?.fire()
            }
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
        if reason == "systemDidWake" {
            guard coreAudioDirectSleepState.phase == .sleeping || usesCoreAudioDirectBackend else { return }
            plog("🔧 Core Audio Direct HAL hardware change (\(reason))")
            coreAudioDirectSleepState.wakeObserver = nil
            coreAudioDirectSleepState.phase = .wakeRecoveryPosted
            markHardwareConfigurationChanged()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
            return
        }
        if coreAudioDirectSleepState.phase == .sleeping {
            return
        }
        if reason == "deviceDisconnected" {
            guard usesCoreAudioDirectBackend || hasActiveExclusiveOutputState else { return }
            plog("🔧 Core Audio Direct HAL hardware change (\(reason))")
            if usesCoreAudioDirectBackend {
                coreAudioDirectFallbackReason = String(localized: "coreaudio_direct_hal_fallback_runtime")
                coreAudioDirectSleepState.phase = .wakeRecoveryPosted
            }
            tearDownCoreAudioDirectBackendForHardwareTransition()
            releaseExclusiveOutput(restoringFormats: true)
            exclusiveSessionDeviceID = nil
            markHardwareConfigurationChanged()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
            return
        }
        guard usesCoreAudioDirectBackend else { return }
        let isFormatOnlyEvent = reason == "nominalSampleRateChanged" || reason == "virtualFormatChanged"
        if isFormatOnlyEvent, !coreAudioDirectHardwareFormatChanged {
            refreshObservedOutputSampleRate()
            return
        }
        plog("🔧 Core Audio Direct HAL hardware change (\(reason))")
        if reason == "systemWillSleep" {
            // Tear down DMA and detach HAL listeners BEFORE restoring mixable
            // hardware formats and releasing Hog Mode, so sleep cleanup cannot
            // self-trigger `.AVAudioEngineConfigurationChange` or re-claim Hog Mode.
            tearDownCoreAudioDirectBackendForHardwareTransition()
            coreAudioDirectSleepState.phase = .sleeping
            coreAudioDirectSleepState.wakeObserver = CoreAudioDirectWakeObserver { [weak self] in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleCoreAudioDirectRecovery(reason: "systemDidWake")
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleCoreAudioDirectRecovery(reason: "systemDidWake")
                    }
                }
            }
            releaseExclusiveOutput(restoringFormats: false)
            markHardwareConfigurationChanged()
            return
        }
        markHardwareConfigurationChanged()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
    }
}
#endif
