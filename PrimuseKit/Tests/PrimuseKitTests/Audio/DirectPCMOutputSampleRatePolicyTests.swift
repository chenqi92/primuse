import Testing
@testable import PrimuseKit

@Suite("Direct PCM output sample rate")
struct DirectPCMOutputSampleRatePolicyTests {
    @Test("A rejected preferred rate uses the actual hardware rate")
    func rejectedRateFallsBack() {
        #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: 44_100,
            actualHardwareSampleRate: 48_000
        ) == 48_000)
    }

    @Test("A matched preferred rate remains bit-exactly labelled")
    func matchedRateIsPreserved() {
        #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: 96_000,
            actualHardwareSampleRate: 96_000
        ) == 96_000)
        #expect(DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: 96_000,
            actualHardwareSampleRate: 96_000
        ))
    }

    @Test("An unknown or invalid source rate still uses a valid route rate")
    func invalidSourceUsesRoute() {
        #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: nil,
            actualHardwareSampleRate: 48_000
        ) == 48_000)
        #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: -1,
            actualHardwareSampleRate: 48_000
        ) == 48_000)
    }

    @Test("An unknown hardware rate never trusts the requested label")
    func unknownHardwareDoesNotGuess() {
        #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: 192_000,
            actualHardwareSampleRate: 0
        ) == nil)
    }

    @Test("The first decoded buffer must match the configured graph")
    func firstBufferCompatibility() {
        #expect(DirectPCMOutputSampleRatePolicy.bufferMatchesGraph(
            bufferSampleRate: 48_000,
            bufferChannelCount: 2,
            graphSampleRate: 48_000,
            graphChannelCount: 2
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.bufferMatchesGraph(
            bufferSampleRate: 96_000,
            bufferChannelCount: 2,
            graphSampleRate: 48_000,
            graphChannelCount: 2
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.bufferMatchesGraph(
            bufferSampleRate: 48_000,
            bufferChannelCount: 1,
            graphSampleRate: 48_000,
            graphChannelCount: 2
        ))
    }

    @Test("Wireless routes keep the sample rate negotiated by the system")
    func wirelessRoutesDoNotChangeNominalRate() {
        for requestedRateIsSupported in [true, false, nil] as [Bool?] {
            #expect(!DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
                requestedSampleRate: 44_100,
                currentHardwareSampleRate: 48_000,
                propertyIsSettable: true,
                requestedRateIsSupported: requestedRateIsSupported,
                isSystemManagedWirelessOutput: true
            ))
        }
    }

    @Test("A wired route changes only to a confirmed valid rate")
    func wiredRouteChangeValidation() {
        #expect(DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: 96_000,
            currentHardwareSampleRate: 48_000,
            propertyIsSettable: true,
            requestedRateIsSupported: true,
            isSystemManagedWirelessOutput: false
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: 96_000,
            currentHardwareSampleRate: 48_000,
            propertyIsSettable: true,
            requestedRateIsSupported: false,
            isSystemManagedWirelessOutput: false
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: 48_000,
            currentHardwareSampleRate: 48_000,
            propertyIsSettable: true,
            requestedRateIsSupported: true,
            isSystemManagedWirelessOutput: false
        ))
    }

    @Test("Only external wired routes stop the engine before requesting a new preferred rate")
    func stopEngineBeforePreferredSampleRateChange() {
        #expect(DirectPCMOutputSampleRatePolicy.shouldStopEngineBeforePreferredSampleRateChange(
            requestedSampleRate: 96_000,
            currentHardwareSampleRate: 48_000,
            isSystemManagedWirelessOutput: false,
            isBuiltInOutput: false
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.shouldStopEngineBeforePreferredSampleRateChange(
            requestedSampleRate: 96_000,
            currentHardwareSampleRate: 48_000,
            isSystemManagedWirelessOutput: false,
            isBuiltInOutput: true
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.shouldStopEngineBeforePreferredSampleRateChange(
            requestedSampleRate: 44_100,
            currentHardwareSampleRate: 48_000,
            isSystemManagedWirelessOutput: true,
            isBuiltInOutput: false
        ))
        #expect(!DirectPCMOutputSampleRatePolicy.shouldStopEngineBeforePreferredSampleRateChange(
            requestedSampleRate: 48_000,
            currentHardwareSampleRate: 48_000,
            isSystemManagedWirelessOutput: false,
            isBuiltInOutput: false
        ))
    }
}

@Suite("Continuous transition sample rate")
struct ContinuousTransitionSampleRatePolicyTests {
    private func plan(
        isHighFidelity: Bool = false,
        follows: Bool = true,
        dsd: Bool = false,
        current: Double? = 44_100,
        next: Double? = 96_000,
        graph: Double? = 44_100,
        hardware: Double? = 96_000,
        sameAlbum: Bool = false,
        withinAlbum: Bool = false
    ) -> ContinuousTransitionPlan {
        ContinuousTransitionSampleRatePolicy.plan(
            isHighFidelity: isHighFidelity,
            followsSourceSampleRate: follows,
            involvesDSD: dsd,
            currentSourceSampleRate: current,
            nextSourceSampleRate: next,
            graphSampleRate: graph,
            nextHardwareSampleRate: hardware,
            isSameAlbum: sameAlbum,
            switchesWithinAlbum: withinAlbum
        )
    }

    @Test("A rate change across albums is handed off to the new hardware rate")
    func crossAlbumChangeHandsOff() {
        #expect(plan() == .sampleRateHandoff(targetSampleRate: 96_000))
        #expect(plan(isHighFidelity: true) == .sampleRateHandoff(targetSampleRate: 96_000))
    }

    @Test("Without rate matching the effects graph stays seamless")
    func noMatchingStaysSeamless() {
        #expect(plan(follows: false) == .seamless)
    }

    @Test("One album stays continuous on the effects graph unless switching inside albums is on")
    func albumContinuity() {
        #expect(plan(sameAlbum: true) == .seamless)
        #expect(plan(sameAlbum: true, withinAlbum: true) == .sampleRateHandoff(targetSampleRate: 96_000))
        // The direct graph cannot resample, so it switches inside an album too.
        #expect(plan(isHighFidelity: true, sameAlbum: true) == .sampleRateHandoff(targetSampleRate: 96_000))
    }

    @Test("Nothing is switched when the device would keep its rate")
    func unchangedHardwareStaysSeamless() {
        // Same rate as the running graph.
        #expect(plan(next: 44_100, hardware: 44_100) == .seamless)
        // The device cannot take the next rate, so a request would not be made.
        #expect(plan(isHighFidelity: true, next: 352_800, hardware: 44_100) == .seamless)
        // The next song matches the device even though the current one did not.
        #expect(plan(current: 176_400, next: 96_000, graph: 96_000, hardware: 96_000) == .seamless)
    }

    @Test("DSD keeps its previous transitions")
    func dsdKeepsPreviousRules() {
        #expect(plan(isHighFidelity: true, dsd: true) == .restart)
        #expect(plan(dsd: true) == .seamless)
    }

    @Test("An unknown successor rate cannot be prepared for")
    func unknownSuccessorRate() {
        #expect(plan(next: nil) == .seamless)
        #expect(plan(isHighFidelity: true, next: nil) == .restart)
        #expect(plan(isHighFidelity: true, current: nil, next: nil) == .seamless)
    }

    @Test("Without a live graph only equal rates stay continuous on the direct graph")
    func missingGraph() {
        #expect(plan(isHighFidelity: true, graph: nil) == .restart)
        #expect(plan(isHighFidelity: true, current: 96_000, graph: nil) == .seamless)
        #expect(plan(graph: nil) == .seamless)
        #expect(plan(isHighFidelity: true, hardware: nil) == .restart)
    }

    @Test("Albums match by id, or by title and album artist when ids are missing")
    func albumIdentity() {
        typealias Key = ContinuousTransitionSampleRatePolicy.AlbumKey
        let byID = Key(albumID: "a1", albumTitle: "Placeholder Waltz", albumArtist: "Kieran Vale")
        #expect(ContinuousTransitionSampleRatePolicy.isSameAlbum(
            byID, Key(albumID: " A1 ", albumTitle: "Other", albumArtist: nil)
        ))
        #expect(!ContinuousTransitionSampleRatePolicy.isSameAlbum(
            byID, Key(albumID: "a2", albumTitle: "Placeholder Waltz", albumArtist: "Kieran Vale")
        ))
        let titled = Key(albumID: nil, albumTitle: "Café Sample", albumArtist: "Café Sample")
        #expect(ContinuousTransitionSampleRatePolicy.isSameAlbum(
            titled, Key(albumID: "x", albumTitle: "cafe sample", albumArtist: "CAFE SAMPLE")
        ))
        #expect(!ContinuousTransitionSampleRatePolicy.isSameAlbum(
            titled, Key(albumID: nil, albumTitle: "Café Sample", albumArtist: "Other")
        ))
        #expect(!ContinuousTransitionSampleRatePolicy.isSameAlbum(
            Key(albumID: nil, albumTitle: " ", albumArtist: "A"),
            Key(albumID: nil, albumTitle: nil, albumArtist: "A")
        ))
    }
}

@Suite("Sample-rate handoff timing")
struct SampleRateHandoffTimingPolicyTests {
    @Test("The switch starts inside closing silence, at most one second early")
    func switchLead() {
        #expect(SampleRateHandoffTimingPolicy.switchLead(trailingSilence: 0.1) == 0)
        #expect(abs(SampleRateHandoffTimingPolicy.switchLead(trailingSilence: 0.5) - 0.45) < 0.000_001)
        #expect(SampleRateHandoffTimingPolicy.switchLead(trailingSilence: 6) == 1)
        #expect(SampleRateHandoffTimingPolicy.switchLead(trailingSilence: .infinity) == 0)
    }

    @Test("The switch frame sits before the boundary by the lead")
    func switchFrame() {
        #expect(SampleRateHandoffTimingPolicy.switchFrame(
            boundaryFrame: 441_000,
            trailingSilentFrames: 44_100 * 3,
            sampleRate: 44_100
        ) == 396_900)
        #expect(SampleRateHandoffTimingPolicy.switchFrame(
            boundaryFrame: 441_000,
            trailingSilentFrames: 2_000,
            sampleRate: 44_100
        ) == nil)
        // Silence longer than the scheduled timeline is clamped to it.
        #expect(SampleRateHandoffTimingPolicy.switchFrame(
            boundaryFrame: 22_050,
            trailingSilentFrames: 441_000,
            sampleRate: 44_100
        ) == 2_205)
        #expect(SampleRateHandoffTimingPolicy.switchFrame(
            boundaryFrame: 441_000,
            trailingSilentFrames: 44_100,
            sampleRate: 0
        ) == nil)
    }

    @Test("Pre-roll completes on duration, bytes or buffer count")
    func preroll() {
        #expect(!SampleRateHandoffTimingPolicy.prerollIsComplete(
            heldDuration: 1,
            heldBytes: 1_000,
            heldBufferCount: 10
        ))
        #expect(SampleRateHandoffTimingPolicy.prerollIsComplete(
            heldDuration: 2,
            heldBytes: 1_000,
            heldBufferCount: 10
        ))
        #expect(SampleRateHandoffTimingPolicy.prerollIsComplete(
            heldDuration: 0.5,
            heldBytes: SampleRateHandoffTimingPolicy.maximumPrerollBytes,
            heldBufferCount: 10
        ))
        // Tiny decoder buffers must not outgrow the scheduling gate's count.
        #expect(SampleRateHandoffTimingPolicy.prerollIsComplete(
            heldDuration: 0.5,
            heldBytes: 1_000,
            heldBufferCount: SampleRateHandoffTimingPolicy.maximumPrerollBufferCount
        ))
    }
}

@Suite("AirPlay buffered playback policy")
struct AirPlayBufferedPlaybackPolicyTests {
    private func isEligible(
        isAirPlayOutput: Bool = true,
        isDSDCarrier: Bool = false,
        isLiveRadio: Bool = false,
        isAppleMusic: Bool = false,
        isCasting: Bool = false,
        isKaraokeActive: Bool = false,
        isMedleyActive: Bool = false,
        isHighFidelityOutput: Bool = false,
        equalizerEnabled: Bool = false,
        effectsEnabled: Bool = false,
        spatialAudioEnabled: Bool = false,
        crossfadeEnabled: Bool = false,
        requestedPitchSemitones: Int = 0,
        varispeedActive: Bool = false,
        musicHapticsActive: Bool = false
    ) -> Bool {
        AirPlayBufferedPlaybackPolicy.shouldUseSampleBufferBackend(
            isAirPlayOutput: isAirPlayOutput,
            isDSDCarrier: isDSDCarrier,
            isLiveRadio: isLiveRadio,
            isAppleMusic: isAppleMusic,
            isCasting: isCasting,
            isKaraokeActive: isKaraokeActive,
            isMedleyActive: isMedleyActive,
            isHighFidelityOutput: isHighFidelityOutput,
            equalizerEnabled: equalizerEnabled,
            effectsEnabled: effectsEnabled,
            spatialAudioEnabled: spatialAudioEnabled,
            crossfadeEnabled: crossfadeEnabled,
            requestedPitchSemitones: requestedPitchSemitones,
            varispeedActive: varispeedActive,
            musicHapticsActive: musicHapticsActive
        )
    }

    @Test("AirPlay routes without real-time AU DSP use the sample-buffer backend for every format")
    func cleanAirPlayIsEligible() {
        #expect(isEligible())
        #expect(!isEligible(isAirPlayOutput: false))
        #expect(!isEligible(isDSDCarrier: true))
    }

    @Test("High fidelity ignores bypassed AU DSP except 64-bit EQ, while effects mode checks each real-time AU knob")
    func dspEligibility() {
        #expect(isEligible(
            isHighFidelityOutput: true,
            equalizerEnabled: false,
            effectsEnabled: true,
            spatialAudioEnabled: true,
            crossfadeEnabled: true,
            requestedPitchSemitones: 2,
            varispeedActive: true,
            musicHapticsActive: true
        ))
        #expect(!isEligible(
            isHighFidelityOutput: true,
            equalizerEnabled: true
        ))
        #expect(!isEligible(equalizerEnabled: true))
        #expect(!isEligible(effectsEnabled: true))
        #expect(!isEligible(spatialAudioEnabled: true))
        #expect(!isEligible(crossfadeEnabled: true))
        #expect(!isEligible(requestedPitchSemitones: -1))
        #expect(!isEligible(varispeedActive: true))
        #expect(!isEligible(musicHapticsActive: true))
    }

    @Test("External and dual-node modes stay off the sample-buffer backend")
    func specialModesExcluded() {
        #expect(!isEligible(isLiveRadio: true))
        #expect(!isEligible(isAppleMusic: true))
        #expect(!isEligible(isCasting: true))
        #expect(!isEligible(isKaraokeActive: true))
        #expect(!isEligible(isMedleyActive: true))
    }

    @Test("ReplayGain gain split keeps renderer volume in 0...1 and applies positive boost to samples")
    func gainSplitBehavior() {
        let unity = AirPlayBufferedPlaybackPolicy.gainSplit(userVolume: 0.8, programVolume: 1.0)
        #expect(abs(unity.rendererVolume - 0.8) < 0.0001)
        #expect(unity.sampleScale == 1.0)

        let attenuated = AirPlayBufferedPlaybackPolicy.gainSplit(userVolume: 0.8, programVolume: 0.5)
        #expect(abs(attenuated.rendererVolume - 0.4) < 0.0001)
        #expect(attenuated.sampleScale == 1.0)

        let boosted = AirPlayBufferedPlaybackPolicy.gainSplit(userVolume: 0.75, programVolume: 1.8)
        #expect(abs(boosted.rendererVolume - 0.75) < 0.0001)
        #expect(abs(boosted.sampleScale - 1.8) < 0.0001)

        let capped = AirPlayBufferedPlaybackPolicy.gainSplit(userVolume: 1.0, programVolume: 9.0)
        #expect(capped.sampleScale == AirPlayBufferedPlaybackPolicy.maximumPositiveSampleScale)
    }

    @Test("AirPlay preserves source PCM irrespective of hardware matching or USB output constraints")
    func independentAirPlayRate() {
        for hz in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let device = hz == 48_000 ? 44_100.0 : 48_000.0
            #expect(AirPlayBufferedPlaybackPolicy.sampleRate(source: hz, hardware: device) == hz)
            #expect(AirPlayBufferedPlaybackPolicy.sampleRate(source: hz, hardware: device, rejected: [hz]) == device)
            #expect(DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
                requestedSourceSampleRate: hz, actualHardwareSampleRate: device
            ) == device)
        }
        #expect(AirPlayBufferedPlaybackPolicy.sampleRate(source: 44_100, hardware: 0, rejected: [96_000, 192_000]) == 44_100)
        for hz: Double? in [nil, .nan, .infinity, -1, 0, 2_822_400] {
            #expect(AirPlayBufferedPlaybackPolicy.sampleRate(source: hz, hardware: 44_100) == 44_100)
            #expect(AirPlayBufferedPlaybackPolicy.sampleRate(source: hz, hardware: 0) == 48_000)
        }
    }

    @Test("Mixed-rate gapless boundaries and automatic flush use one exact presentation timeline")
    func commonAirPlayClock() {
        let scale = Double(AirPlayBufferedPlaybackPolicy.timelineTimescale)
        var total: Int64 = 0
        for hz in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let step = AirPlayBufferedPlaybackPolicy.ticksPerFrame(at: hz)
            #expect(step.rounded() == step)
            total += Int64(hz) * Int64(step)
        }
        #expect(Double(total) == 8 * scale)
        #expect(AirPlayBufferedPlaybackPolicy.automaticFlushRecoveryTime(
            flushTimeSeconds: 8.625, sampleTimeOffset: total, sampleRate: scale,
            timelineOrigin: 120, fallbackCurrentTime: 0
        ) == 120.625)
    }

    @Test("Automatic flush recovery maps synchronizer media time back to song timeline")
    func automaticFlushRecoveryMath() {
        let time = AirPlayBufferedPlaybackPolicy.automaticFlushRecoveryTime(
            flushTimeSeconds: 200.5,
            sampleTimeOffset: 48_000 * 180,
            sampleRate: 48_000,
            timelineOrigin: 10.0,
            fallbackCurrentTime: 42.0
        )
        #expect(abs(time - 30.5) < 0.001)

        let fallback = AirPlayBufferedPlaybackPolicy.automaticFlushRecoveryTime(
            flushTimeSeconds: nil,
            sampleTimeOffset: 0,
            sampleRate: 48_000,
            timelineOrigin: 0,
            fallbackCurrentTime: 42.0
        )
        #expect(abs(fallback - 42.0) < 0.001)
    }

    @Test("Media time converts to exact sample frame cursor")
    func mediaTimeToFramePosition() {
        #expect(AirPlayBufferedPlaybackPolicy.framePosition(mediaTimeSeconds: 2.5, sampleRate: 48_000) == 120_000)
        #expect(AirPlayBufferedPlaybackPolicy.framePosition(mediaTimeSeconds: -1, sampleRate: 48_000) == nil)
        #expect(AirPlayBufferedPlaybackPolicy.framePosition(mediaTimeSeconds: 1, sampleRate: 0) == nil)
    }
}

@Suite("High-fidelity direct output policy")
struct HighFidelityOutputPolicyTests {
    @Test("Direct processor attaches only for High-Fidelity PCM when EQ or ReplayGain is enabled")
    func directProcessorAttachment() {
        #expect(!HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true, isDSDCarrier: false, equalizerEnabled: false, replayGainEnabled: false
        ))
        #expect(HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true, isDSDCarrier: false, equalizerEnabled: true, replayGainEnabled: false
        ))
        #expect(HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true, isDSDCarrier: false, equalizerEnabled: false, replayGainEnabled: true
        ))
        #expect(HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true, isDSDCarrier: false, equalizerEnabled: true, replayGainEnabled: true
        ))
        #expect(!HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true, isDSDCarrier: true, equalizerEnabled: true, replayGainEnabled: true
        ))
        #expect(!HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: false, isDSDCarrier: false, equalizerEnabled: true, replayGainEnabled: true
        ))
    }

    @Test("ReplayGain and 64-bit EQ run on PCM and bypass for DoP DSD, pending opt-in, or unsupported direct formats")
    func replayGainAndEqualizerBypass() {
        #expect(HighFidelityOutputPolicy.allowsReplayGain(replayGainEnabled: true, isDSDCarrier: false))
        #expect(!HighFidelityOutputPolicy.allowsReplayGain(replayGainEnabled: true, isDSDCarrier: true))
        #expect(!HighFidelityOutputPolicy.allowsReplayGain(
            replayGainEnabled: true, isDSDCarrier: false, directProcessorFormatUnsupported: true
        ))
        #expect(!HighFidelityOutputPolicy.allowsReplayGain(
            outputModeIsHighFidelity: true,
            replayGainEnabled: true,
            isDSDCarrier: false,
            highFidelityDirectDSPAllowed: false
        ))
        #expect(HighFidelityOutputPolicy.allowsReplayGain(
            outputModeIsHighFidelity: false,
            replayGainEnabled: true,
            isDSDCarrier: false,
            highFidelityDirectDSPAllowed: false
        ))
        #expect(!HighFidelityOutputPolicy.allowsReplayGain(replayGainEnabled: false, isDSDCarrier: false))
        #expect(!HighFidelityOutputPolicy.isEqualizerBypassed(isDSDCarrier: false))
        #expect(HighFidelityOutputPolicy.isEqualizerBypassed(isDSDCarrier: true))
        #expect(HighFidelityOutputPolicy.isEqualizerBypassed(
            isDSDCarrier: false, directProcessorFormatUnsupported: true
        ))
        #expect(HighFidelityOutputPolicy.bypassReason(
            outputModeIsHighFidelity: true, isDSDCarrier: true, highFidelityDirectDSPAllowed: false
        ) == .dsdCarrier)
        #expect(HighFidelityOutputPolicy.bypassReason(
            outputModeIsHighFidelity: true, isDSDCarrier: false, highFidelityDirectDSPAllowed: false
        ) == .pendingHighFidelityOptIn)
        #expect(HighFidelityOutputPolicy.bypassReason(
            outputModeIsHighFidelity: true, isDSDCarrier: false, directProcessorFormatUnsupported: true
        ) == .unsupportedFormat)
        #expect(!HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: true,
            isDSDCarrier: false,
            equalizerEnabled: true,
            replayGainEnabled: true,
            highFidelityDirectDSPAllowed: false
        ))
    }
}
