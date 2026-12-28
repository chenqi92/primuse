import Foundation
import Testing
@testable import PrimuseKit

@Suite("DSD output probe policy")
struct DSDOutputProbePolicyTests {
    @Test("A non-DSD track opens no DSD decoder")
    func nonDSDNeedsNoProbe() {
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: false,
                outputModeIsHighFidelity: true,
                dsdPlaybackModeIsPCM: false
            ) == .none
        )
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: false,
                outputModeIsHighFidelity: false,
                dsdPlaybackModeIsPCM: true
            ) == .none
        )
    }

    @Test("A DSP-free graph with DoP allowed probes DoP before PCM")
    func highFidelityProbesDoPFirst() {
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: true,
                outputModeIsHighFidelity: true,
                dsdPlaybackModeIsPCM: false
            ) == .dopThenPCM
        )
    }

    @Test("Pinning the DSD mode to PCM skips the DoP probe")
    func pinnedPCMModeSkipsDoP() {
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: true,
                outputModeIsHighFidelity: true,
                dsdPlaybackModeIsPCM: true
            ) == .pcmOnly
        )
    }

    @Test("An effects graph never carries DoP")
    func effectsGraphProbesPCMOnly() {
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: true,
                outputModeIsHighFidelity: false,
                dsdPlaybackModeIsPCM: false
            ) == .pcmOnly
        )
        #expect(
            DSDOutputProbePolicy.required(
                isLocalDSD: true,
                outputModeIsHighFidelity: false,
                dsdPlaybackModeIsPCM: true
            ) == .pcmOnly
        )
    }

    @Test("A PCM probe is required for every local DSD track")
    func everyLocalDSDProbesPCM() {
        for highFidelity in [true, false] {
            for pinnedPCM in [true, false] {
                #expect(
                    DSDOutputProbePolicy.required(
                        isLocalDSD: true,
                        outputModeIsHighFidelity: highFidelity,
                        dsdPlaybackModeIsPCM: pinnedPCM
                    ) != .none
                )
            }
        }
    }

    @Test("Effects mode reports a DoP fallback reason only when Prefer DoP is explicitly selected")
    func effectsModeFallbackReason() {
        #expect(
            DSDOutputProbePolicy.effectsModeFallbackReason(
                isLocalDSD: true,
                outputModeIsHighFidelity: false,
                prefersExplicitDoP: true
            ) == .effectsOutputMode
        )
        #expect(
            DSDOutputProbePolicy.effectsModeFallbackReason(
                isLocalDSD: true,
                outputModeIsHighFidelity: false,
                prefersExplicitDoP: false
            ) == nil
        )
        #expect(
            DSDOutputProbePolicy.effectsModeFallbackReason(
                isLocalDSD: true,
                outputModeIsHighFidelity: true,
                prefersExplicitDoP: true
            ) == nil
        )
        #expect(
            DSDOutputProbePolicy.effectsModeFallbackReason(
                isLocalDSD: false,
                outputModeIsHighFidelity: false,
                prefersExplicitDoP: true
            ) == nil
        )
    }

    @Test("Built-in, wireless, and shared/capture sessions reject DoP with specific reasons")
    func routeRejectionReason() {
        #expect(
            DSDOutputProbePolicy.routeRejectionReason(
                isBuiltInOutput: true,
                isSystemManagedWirelessOutput: false,
                isSharedOrCaptureSession: false
            ) == .incompatibleRoute
        )
        #expect(
            DSDOutputProbePolicy.routeRejectionReason(
                isBuiltInOutput: false,
                isSystemManagedWirelessOutput: true,
                isSharedOrCaptureSession: false
            ) == .incompatibleRoute
        )
        #expect(
            DSDOutputProbePolicy.routeRejectionReason(
                isBuiltInOutput: false,
                isSystemManagedWirelessOutput: false,
                isSharedOrCaptureSession: true
            ) == .sharedAudioSession
        )
        #expect(
            DSDOutputProbePolicy.routeRejectionReason(
                isBuiltInOutput: false,
                isSystemManagedWirelessOutput: false,
                isSharedOrCaptureSession: false
            ) == nil
        )
    }
}
