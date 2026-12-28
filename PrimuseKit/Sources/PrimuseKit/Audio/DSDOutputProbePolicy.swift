import Foundation

/// Which DSD header probes an output-pipeline negotiation has to perform.
public enum DSDOutputProbe: Sendable, Equatable {
    /// Not a local DSD file — no DSD decoder is opened at all.
    case none
    /// Only the PCM conversion format is probed.
    case pcmOnly
    /// The DoP carrier format is probed first; PCM remains the fallback.
    case dopThenPCM
}

/// Specific reason why DSD playback fell back from DoP to PCM conversion.
public enum DSDDoPFallbackReason: Sendable, Equatable {
    /// Output mode is Effects rather than High-Fidelity Direct while Prefer DoP is selected.
    case effectsOutputMode
    /// Active route is built-in speaker/receiver or wireless (AirPlay / Bluetooth).
    case incompatibleRoute
    /// Audio session is mixing with other apps or capturing microphone input.
    case sharedAudioSession
    /// Output route or active backend could not negotiate the required DoP carrier sample rate.
    case unsupportedCarrierRate(carrierSampleRate: Double?)
    /// Output device or render graph rejected the DoP carrier format, bit depth, or channel count.
    case carrierFormatRejected
}

/// DoP is only a candidate for a DSP-free graph whose DSD mode has not been
/// pinned to PCM. Every other local DSD file goes straight to the PCM probe.
public enum DSDOutputProbePolicy {
    public static func required(
        isLocalDSD: Bool,
        outputModeIsHighFidelity: Bool,
        dsdPlaybackModeIsPCM: Bool
    ) -> DSDOutputProbe {
        guard isLocalDSD else { return .none }
        guard outputModeIsHighFidelity, !dsdPlaybackModeIsPCM else { return .pcmOnly }
        return .dopThenPCM
    }

    /// Surfaces a fallback reason when the user explicitly chose Prefer DoP
    /// while keeping Effects output mode active.
    public static func effectsModeFallbackReason(
        isLocalDSD: Bool,
        outputModeIsHighFidelity: Bool,
        prefersExplicitDoP: Bool
    ) -> DSDDoPFallbackReason? {
        guard isLocalDSD, !outputModeIsHighFidelity, prefersExplicitDoP else { return nil }
        return .effectsOutputMode
    }

    /// Evaluates whether the active output route and audio session can carry
    /// a bit-perfect DoP stream without mixing or wireless re-encoding.
    public static func routeRejectionReason(
        isBuiltInOutput: Bool,
        isSystemManagedWirelessOutput: Bool,
        isSharedOrCaptureSession: Bool
    ) -> DSDDoPFallbackReason? {
        if isBuiltInOutput || isSystemManagedWirelessOutput {
            return .incompatibleRoute
        }
        if isSharedOrCaptureSession {
            return .sharedAudioSession
        }
        return nil
    }
}
