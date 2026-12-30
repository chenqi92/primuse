import Foundation

/// Chooses the format label for the DSP-free PCM graph after the output route
/// has negotiated its real hardware rate. A preferred rate is only a request;
/// feeding buffers labelled with a rejected source rate can make PCM render at
/// the wrong speed and pitch.
public enum DirectPCMOutputSampleRatePolicy {
    public static let minimumSampleRate = 8_000.0
    public static let maximumSampleRate = 384_000.0
    public static let matchTolerance = 1.0
    #if os(macOS)
    public static let platformMaximumSampleRate = CoreAudioDirectOutputPolicy.maximumDoPSampleRate
    public static let platformMaximumPCMSampleRate = CoreAudioDirectOutputPolicy.maximumPCMSampleRate
    #else
    public static let platformMaximumSampleRate = maximumSampleRate
    public static let platformMaximumPCMSampleRate = maximumSampleRate
    #endif

    public static func resolvedSampleRate(
        requestedSourceSampleRate: Double?,
        actualHardwareSampleRate: Double,
        maximumSampleRate: Double = DirectPCMOutputSampleRatePolicy.maximumSampleRate
    ) -> Double? {
        guard isValid(actualHardwareSampleRate, maximum: maximumSampleRate) else { return nil }
        guard let requestedSourceSampleRate,
              isValid(requestedSourceSampleRate, maximum: maximumSampleRate) else {
            return actualHardwareSampleRate
        }
        return abs(requestedSourceSampleRate - actualHardwareSampleRate) < matchTolerance
            ? requestedSourceSampleRate
            : actualHardwareSampleRate
    }

    public static func hardwareMatches(
        requestedSampleRate: Double,
        actualHardwareSampleRate: Double,
        maximumSampleRate: Double = DirectPCMOutputSampleRatePolicy.maximumSampleRate
    ) -> Bool {
        isValid(requestedSampleRate, maximum: maximumSampleRate)
            && isValid(actualHardwareSampleRate, maximum: maximumSampleRate)
            && abs(requestedSampleRate - actualHardwareSampleRate) < matchTolerance
    }

    /// Wireless routes negotiate their own clock and can change it while the
    /// stream is active. Writing their nominal rate from the app can trigger a
    /// second hardware reconfiguration and leave an existing audio graph with
    /// stale formats. Wired outputs may opt in only when Core Audio confirms
    /// the request is settable and supported.
    public static func shouldRequestNominalSampleRateChange(
        requestedSampleRate: Double,
        currentHardwareSampleRate: Double,
        propertyIsSettable: Bool,
        requestedRateIsSupported: Bool?,
        isSystemManagedWirelessOutput: Bool,
        maximumSampleRate: Double = DirectPCMOutputSampleRatePolicy.maximumSampleRate
    ) -> Bool {
        !isSystemManagedWirelessOutput
            && propertyIsSettable
            && requestedRateIsSupported != false
            && isValid(requestedSampleRate, maximum: maximumSampleRate)
            && isValid(currentHardwareSampleRate, maximum: maximumSampleRate)
            && !hardwareMatches(
                requestedSampleRate: requestedSampleRate,
                actualHardwareSampleRate: currentHardwareSampleRate,
                maximumSampleRate: maximumSampleRate
            )
    }

    /// External wired routes on iOS (such as USB DACs) may ignore a preferred
    /// sample rate write while an active render graph is still running I/O.
    /// Built-in speakers and wireless routes stay on their system clock and
    /// must not pay the stop/reactivate cost.
    public static func shouldStopEngineBeforePreferredSampleRateChange(
        requestedSampleRate: Double,
        currentHardwareSampleRate: Double,
        isSystemManagedWirelessOutput: Bool,
        isBuiltInOutput: Bool
    ) -> Bool {
        !isBuiltInOutput
            && shouldRequestNominalSampleRateChange(
                requestedSampleRate: requestedSampleRate,
                currentHardwareSampleRate: currentHardwareSampleRate,
                propertyIsSettable: true,
                requestedRateIsSupported: nil,
                isSystemManagedWirelessOutput: isSystemManagedWirelessOutput
            )
    }

    public static func bufferMatchesGraph(
        bufferSampleRate: Double,
        bufferChannelCount: UInt32,
        graphSampleRate: Double,
        graphChannelCount: UInt32,
        maximumSampleRate: Double = DirectPCMOutputSampleRatePolicy.maximumSampleRate
    ) -> Bool {
        isValid(bufferSampleRate, maximum: maximumSampleRate)
            && isValid(graphSampleRate, maximum: maximumSampleRate)
            && abs(bufferSampleRate - graphSampleRate) < matchTolerance
            && bufferChannelCount > 0
            && bufferChannelCount == graphChannelCount
    }

    private static func isValid(_ sampleRate: Double, maximum: Double = DirectPCMOutputSampleRatePolicy.maximumSampleRate) -> Bool {
        sampleRate.isFinite
            && sampleRate >= minimumSampleRate
            && sampleRate <= maximum
    }
}

/// Decides when playback on an AirPlay route (such as a HomePod stereo pair)
/// should render through Apple's `AVSampleBufferAudioRenderer` +
/// `AVSampleBufferRenderSynchronizer` enhanced buffering backend instead of the
/// real-time `AVAudioEngine` graph.
///
/// Unlike `AVPlayer`, `AVSampleBufferAudioRenderer` consumes decoded PCM from
/// Primuse's full decoder pipeline (FLAC, ALAC, MP3, AAC, Opus, APE, DSD→PCM,
/// CUE, progressive transcode streams, ReplayGain, playback speed, Smart Speed,
/// and gapless boundaries) while still opting into AirPlay 2 enhanced audio
/// buffering so stereo HomePod pairs receive pre-rolled timestamped packets.
public enum AirPlayBufferedPlaybackPolicy {
    /// A single clock for adjacent PCM buffers. Each frame of both the 44.1
    /// and 48 kHz families (through 352.8/384 kHz) spans an integral number of ticks.
    public static let timelineTimescale: Int32 = 56_448_000

    public static func ticksPerFrame(at sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate >= 1 else { return 0 }
        return Double(timelineTimescale) / sampleRate
    }

    /// Sample-buffer rendering accepts timestamped PCM independently of the
    /// device clock. Hardware-bound paths still use DirectPCMOutputSampleRatePolicy.
    public static func sampleRate(
        source: Double?, hardware: Double, rejected: Set<Double> = []
    ) -> Double {
        let range = DirectPCMOutputSampleRatePolicy.minimumSampleRate...DirectPCMOutputSampleRatePolicy.maximumSampleRate
        if let source, range.contains(source), source.rounded() == source, !rejected.contains(source) {
            return source
        }
        return range.contains(hardware) ? hardware : 48_000
    }

    /// Lookahead buffer depth (seconds) granted to `DecodedBufferGate` when
    /// AirPlay 2 enhanced buffering is active. Keeps HomePods fed well ahead of
    /// wireless jitter while remaining bounded by the existing 32 MB byte cap.
    public static let enhancedLookaheadSeconds: TimeInterval = 24

    /// Maximum positive linear ReplayGain scale applied in PCM packing.
    public static let maximumPositiveSampleScale: Float = 4.0

    public struct GainSplit: Equatable, Sendable {
        public let rendererVolume: Float
        public let sampleScale: Float

        public init(rendererVolume: Float, sampleScale: Float) {
            self.rendererVolume = rendererVolume
            self.sampleScale = sampleScale
        }
    }

    public static func shouldUseSampleBufferBackend(
        isAirPlayOutput: Bool,
        isDSDCarrier: Bool,
        isLiveRadio: Bool,
        isAppleMusic: Bool,
        isCasting: Bool,
        isKaraokeActive: Bool,
        isMedleyActive: Bool,
        isHighFidelityOutput: Bool,
        equalizerEnabled: Bool,
        effectsEnabled: Bool,
        spatialAudioEnabled: Bool,
        crossfadeEnabled: Bool,
        requestedPitchSemitones: Int,
        varispeedActive: Bool,
        musicHapticsActive: Bool
    ) -> Bool {
        guard isAirPlayOutput,
              !isDSDCarrier,
              !isLiveRadio,
              !isAppleMusic,
              !isCasting,
              !isKaraokeActive,
              !isMedleyActive else {
            return false
        }
        if isHighFidelityOutput {
            return !equalizerEnabled
        }
        return !equalizerEnabled
            && !effectsEnabled
            && !spatialAudioEnabled
            && !crossfadeEnabled
            && requestedPitchSemitones == 0
            && !varispeedActive
            && !musicHapticsActive
    }

    /// Splits user volume (`0...1`) and program ReplayGain (`>= 0`, which may
    /// exceed `1.0` for positive ReplayGain) into `AVSampleBufferAudioRenderer`
    /// volume (`0...1`) plus an optional Float32 PCM sample scale (`>= 1.0`).
    public static func gainSplit(userVolume: Float, programVolume: Float) -> GainSplit {
        let clampedUser = userVolume.isFinite ? min(max(userVolume, 0), 1) : 1
        let clampedProgram = programVolume.isFinite ? max(programVolume, 0) : 1
        if clampedProgram <= 1 {
            return GainSplit(
                rendererVolume: min(max(clampedUser * clampedProgram, 0), 1),
                sampleScale: 1
            )
        }
        return GainSplit(
            rendererVolume: clampedUser,
            sampleScale: min(clampedProgram, maximumPositiveSampleScale)
        )
    }

    /// Converts a synchronizer media time (seconds) to an integer frame cursor
    /// at the backend's sample rate.
    public static func framePosition(
        mediaTimeSeconds: TimeInterval,
        sampleRate: Double
    ) -> Int64? {
        guard mediaTimeSeconds.isFinite,
              mediaTimeSeconds >= 0,
              sampleRate.isFinite,
              sampleRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
              sampleRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate else {
            return nil
        }
        let frames = (mediaTimeSeconds * sampleRate).rounded()
        guard frames.isFinite, frames >= 0, frames < Double(Int64.max) else { return nil }
        return Int64(frames)
    }

    /// Computes the song-timeline position to recover from when AirPlay flushes
    /// enqueued sample buffers automatically (e.g., route change or rate switch).
    public static func automaticFlushRecoveryTime(
        flushTimeSeconds: TimeInterval?,
        sampleTimeOffset: Int64,
        sampleRate: Double,
        timelineOrigin: TimeInterval,
        fallbackCurrentTime: TimeInterval
    ) -> TimeInterval {
        if let flushTimeSeconds,
           flushTimeSeconds.isFinite,
           flushTimeSeconds >= 0,
           sampleRate.isFinite,
           sampleRate > 0 {
            let offsetSeconds = Double(max(0, sampleTimeOffset)) / sampleRate
            let trackRelative = max(0, flushTimeSeconds - offsetSeconds)
            return max(0, trackRelative + max(0, timelineOrigin))
        }
        return fallbackCurrentTime.isFinite ? max(0, fallbackCurrentTime) : 0
    }
}

/// Defines which minimal 64-bit processing is permitted on the High-Fidelity
/// Direct output path without materializing the full effects graph.
public enum HighFidelityOutputPolicy {
    /// Specific reason why 64-bit EQ / ReplayGain are bypassed on the active
    /// output path so UI alerts and playback gain logic share one predicate.
    public enum DirectProcessingBypassReason: Equatable, Sendable {
        case dsdCarrier
        case unsupportedFormat
        case pendingHighFidelityOptIn
    }

    public static func bypassReason(
        outputModeIsHighFidelity: Bool = false,
        isDSDCarrier: Bool,
        directProcessorFormatUnsupported: Bool = false,
        highFidelityDirectDSPAllowed: Bool = true
    ) -> DirectProcessingBypassReason? {
        if isDSDCarrier { return .dsdCarrier }
        if outputModeIsHighFidelity && !highFidelityDirectDSPAllowed {
            return .pendingHighFidelityOptIn
        }
        if directProcessorFormatUnsupported { return .unsupportedFormat }
        return nil
    }

    /// Whether High-Fidelity Direct mode should splice the 64-bit
    /// `ParametricEqualizerUnit` between the primary player and output node.
    /// DoP DSD carriers always stay strictly bit-perfect direct, and upgrading
    /// High-Fidelity Direct installs stay bit-perfect until opted in.
    public static func requiresDirectProcessor(
        outputModeIsHighFidelity: Bool,
        isDSDCarrier: Bool,
        equalizerEnabled: Bool,
        replayGainEnabled: Bool,
        highFidelityDirectDSPAllowed: Bool = true
    ) -> Bool {
        outputModeIsHighFidelity
            && highFidelityDirectDSPAllowed
            && !isDSDCarrier
            && (equalizerEnabled || replayGainEnabled)
    }

    /// Whether ReplayGain may scale the audio stream.
    /// Active in both Effects and High-Fidelity PCM; bypassed for DoP DSD carriers,
    /// pending High-Fidelity opt-in, or unsupported direct-processor formats.
    public static func allowsReplayGain(
        outputModeIsHighFidelity: Bool = false,
        replayGainEnabled: Bool,
        isDSDCarrier: Bool,
        directProcessorFormatUnsupported: Bool = false,
        highFidelityDirectDSPAllowed: Bool = true
    ) -> Bool {
        replayGainEnabled
            && bypassReason(
                outputModeIsHighFidelity: outputModeIsHighFidelity,
                isDSDCarrier: isDSDCarrier,
                directProcessorFormatUnsupported: directProcessorFormatUnsupported,
                highFidelityDirectDSPAllowed: highFidelityDirectDSPAllowed
            ) == nil
    }

    /// Whether 64-bit Parametric EQ is bypassed by the active output path.
    /// Active in both Effects and High-Fidelity PCM; bypassed for DoP DSD carriers,
    /// pending High-Fidelity opt-in, or unsupported direct-processor formats.
    public static func isEqualizerBypassed(
        outputModeIsHighFidelity: Bool = false,
        isDSDCarrier: Bool,
        directProcessorFormatUnsupported: Bool = false,
        highFidelityDirectDSPAllowed: Bool = true
    ) -> Bool {
        bypassReason(
            outputModeIsHighFidelity: outputModeIsHighFidelity,
            isDSDCarrier: isDSDCarrier,
            directProcessorFormatUnsupported: directProcessorFormatUnsupported,
            highFidelityDirectDSPAllowed: highFidelityDirectDSPAllowed
        ) != nil
    }
}
