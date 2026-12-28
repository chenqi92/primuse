import Foundation

/// User-selectable tactile profiles shaping rhythmic transient clarity, micro-body weight,
/// beat-gap silence gating, and controlled harmonic swells (#469).
///
/// `classic` is opt-in and brings back the original onset and bass mapping
/// (`MusicHapticsClassicAnalyzer`): an always-on texture plus plain taps, without neural guidance.
/// Every style stays still while a song is quiet; the livelier ones let more hits through when it is loud.
public enum MusicHapticsStyle: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case balanced
    case bassFocus
    case rhythmFocus
    case subtle
    case immersive
    case classic
    case custom

    public var id: String { rawValue }

    /// True when this style is analyzed by the original mapping instead of the HPSS pipeline.
    public var usesClassicMapping: Bool { self == .classic }

    public var parameters: MusicHapticsStyleParameters {
        switch self {
        case .balanced:
            MusicHapticsStyleParameters(
                continuousGain: 0.36,
                continuousBassWeight: 0.62,
                continuousMidWeight: 0.28,
                continuousHighWeight: 0.10,
                continuousSharpnessBase: 0.14,
                continuousSharpnessSpectralScale: 0.38,
                beatGapSuppression: 0.86,
                transientBodyScale: 0.78,
                kickThreshold: 1.38,
                punchThreshold: 1.48,
                snareThreshold: 1.52,
                hiHatThreshold: 1.95,
                kickGain: 0.94,
                punchGain: 0.76,
                snareGain: 0.80,
                hiHatGain: 0.34,
                bassAttackGain: 0.56,
                transientMinSpacingSeconds: 0.055,
                tapHoldBack: 0.75,
                attackTimeSeconds: 0.035,
                releaseTimeSeconds: 0.095
            )
        case .bassFocus:
            MusicHapticsStyleParameters(
                continuousGain: 0.48,
                continuousBassWeight: 0.82,
                continuousMidWeight: 0.14,
                continuousHighWeight: 0.04,
                continuousSharpnessBase: 0.08,
                continuousSharpnessSpectralScale: 0.20,
                beatGapSuppression: 0.76,
                transientBodyScale: 1.00,
                kickThreshold: 1.22,
                punchThreshold: 1.45,
                snareThreshold: 1.85,
                hiHatThreshold: 2.50,
                kickGain: 1.00,
                punchGain: 0.84,
                snareGain: 0.54,
                hiHatGain: 0.18,
                bassAttackGain: 0.78,
                transientMinSpacingSeconds: 0.062,
                tapHoldBack: 0.80,
                attackTimeSeconds: 0.032,
                releaseTimeSeconds: 0.125
            )
        case .rhythmFocus:
            MusicHapticsStyleParameters(
                continuousGain: 0.18,
                continuousBassWeight: 0.52,
                continuousMidWeight: 0.34,
                continuousHighWeight: 0.14,
                continuousSharpnessBase: 0.20,
                continuousSharpnessSpectralScale: 0.44,
                beatGapSuppression: 0.95,
                transientBodyScale: 0.54,
                kickThreshold: 1.24,
                punchThreshold: 1.32,
                snareThreshold: 1.36,
                hiHatThreshold: 1.68,
                kickGain: 1.00,
                punchGain: 0.86,
                snareGain: 0.92,
                hiHatGain: 0.48,
                bassAttackGain: 0.64,
                transientMinSpacingSeconds: 0.045,
                tapHoldBack: 0.50,
                attackTimeSeconds: 0.022,
                releaseTimeSeconds: 0.065
            )
        case .subtle:
            MusicHapticsStyleParameters(
                continuousGain: 0.22,
                continuousBassWeight: 0.60,
                continuousMidWeight: 0.28,
                continuousHighWeight: 0.12,
                continuousSharpnessBase: 0.10,
                continuousSharpnessSpectralScale: 0.26,
                beatGapSuppression: 0.90,
                transientBodyScale: 0.38,
                kickThreshold: 1.72,
                punchThreshold: 1.82,
                snareThreshold: 1.92,
                hiHatThreshold: 2.45,
                kickGain: 0.58,
                punchGain: 0.46,
                snareGain: 0.44,
                hiHatGain: 0.18,
                bassAttackGain: 0.36,
                transientMinSpacingSeconds: 0.080,
                tapHoldBack: 1.00,
                attackTimeSeconds: 0.050,
                releaseTimeSeconds: 0.135
            )
        case .immersive:
            MusicHapticsStyleParameters(
                continuousGain: 0.56,
                continuousBassWeight: 0.56,
                continuousMidWeight: 0.30,
                continuousHighWeight: 0.14,
                continuousSharpnessBase: 0.16,
                continuousSharpnessSpectralScale: 0.50,
                beatGapSuppression: 0.64,
                transientBodyScale: 0.94,
                kickThreshold: 1.28,
                punchThreshold: 1.38,
                snareThreshold: 1.44,
                hiHatThreshold: 1.80,
                kickGain: 1.00,
                punchGain: 0.88,
                snareGain: 0.88,
                hiHatGain: 0.42,
                bassAttackGain: 0.72,
                transientMinSpacingSeconds: 0.050,
                tapHoldBack: 0.55,
                attackTimeSeconds: 0.028,
                releaseTimeSeconds: 0.115
            )
        case .classic:
            // The original default profile. Classic has no beat-gap gate, decaying bodies, thinning or
            // punch layer; the punch values only let the Settings preview stand in a bass attack.
            MusicHapticsStyleParameters(
                continuousGain: 0.72,
                continuousBassWeight: 0.56,
                continuousMidWeight: 0.30,
                continuousHighWeight: 0.14,
                continuousSharpnessBase: 0.16,
                continuousSharpnessSpectralScale: 0.44,
                beatGapSuppression: 0,
                transientBodyScale: 0,
                kickThreshold: 1.45,
                punchThreshold: 1.13,
                snareThreshold: 1.65,
                hiHatThreshold: 2.05,
                kickGain: 0.90,
                punchGain: 0.58,
                snareGain: 0.74,
                hiHatGain: 0.34,
                bassAttackGain: 0.58,
                transientMinSpacingSeconds: 0.060,
                tapHoldBack: 0,
                attackTimeSeconds: 0.042,
                releaseTimeSeconds: 0.175
            )
        case .custom:
            MusicHapticsCustomProfile.default.makeParameters()
        }
    }
}

public struct MusicHapticsStyleParameters: Equatable, Sendable {
    public let continuousGain: Float
    public let continuousBassWeight: Float
    public let continuousMidWeight: Float
    public let continuousHighWeight: Float
    public let continuousSharpnessBase: Float
    public let continuousSharpnessSpectralScale: Float
    /// How strongly active rhythmic beats suppress sustained background buzz (`0...1`).
    public let beatGapSuppression: Float
    /// Multiplier for short decaying micro-body envelopes (`30–80 ms`) attached to percussive hits.
    public let transientBodyScale: Float
    public let kickThreshold: Float
    public let punchThreshold: Float
    public let snareThreshold: Float
    public let hiHatThreshold: Float
    public let kickGain: Float
    public let punchGain: Float
    public let snareGain: Float
    public let hiHatGain: Float
    public let bassAttackGain: Float
    public let transientMinSpacingSeconds: TimeInterval
    /// How strongly the after-feel of recent taps holds back the next one: 0 lets every hit through,
    /// higher values thin dense passages to their strongest hits.
    public let tapHoldBack: Float
    public let attackTimeSeconds: TimeInterval
    public let releaseTimeSeconds: TimeInterval
}

/// Song metadata genre hint used as a prior alongside real-time acoustic pulse analysis.
public enum MusicHapticsGenreHint: String, Codable, Sendable, CaseIterable {
    case unknown
    case electronicDance
    case pop
    case rockHipHop
    case classicalOrchestral
    case balladAcoustic

    public static func classify(genreTag: String?) -> MusicHapticsGenreHint {
        let names = GenreTagValues.names(in: genreTag)
        guard !names.isEmpty else { return .unknown }

        for raw in names {
            let lower = raw.lowercased()
            if containsAny(lower, [
                "electronic", "edm", "dance", "house", "techno", "trance", "dubstep",
                "drum & bass", "drum and bass", "dnb", "synthwave", "club", "future bass",
                // CJK genre metadata tags ("\u{7535}\u{97F3}", "\u{7535}\u{5B50}", "\u{821E}\u{66F2}")
                "\u{7535}\u{97F3}", "\u{7535}\u{5B50}", "\u{821E}\u{66F2}",
            ]) {
                return .electronicDance
            }
            if containsAny(lower, [
                "classical", "orchestra", "orchestral", "symphony", "chamber", "baroque",
                "opera", "soundtrack", "score", "piano", "violin", "cello", "instrumental",
                "\u{53E4}\u{5178}", "\u{4EA4}\u{54CD}", "\u{7BA1}\u{5F26}", "\u{7EAF}\u{97F3}\u{4E50}", "\u{94A2}\u{7434}", "\u{539F}\u{58F0}\u{914D}\u{4E50}",
            ]) {
                return .classicalOrchestral
            }
            if containsAny(lower, [
                "rock", "metal", "punk", "grunge", "hip-hop", "hip hop", "rap", "trap",
                "funk", "hardcore", "\u{6447}\u{6EDA}", "\u{91D1}\u{5C5E}", "\u{670B}\u{514B}", "\u{8BF4}\u{5531}", "\u{563B}\u{54C8}",
            ]) {
                return .rockHipHop
            }
            if containsAny(lower, [
                "ballad", "acoustic", "folk", "singer-songwriter", "ambient", "sleep",
                "meditation", "new age", "jazz", "blues", "lo-fi", "lofi", "bossa",
                "\u{6292}\u{60C5}", "\u{6C11}\u{8C23}", "\u{7235}\u{58EB}", "\u{84DD}\u{8C03}", "\u{52A9}\u{7720}", "\u{73AF}\u{5883}", "\u{8F7B}\u{97F3}\u{4E50}",
            ]) {
                return .balladAcoustic
            }
            if containsAny(lower, [
                "pop", "c-pop", "k-pop", "j-pop", "mandopop", "cantopop", "r&b", "soul",
                "disco", "indie", "\u{6D41}\u{884C}", "\u{534E}\u{8BED}", "\u{7CA4}\u{8BED}", "\u{56FD}\u{8BED}",
            ]) {
                return .pop
            }
        }
        return .unknown
    }

    private static func containsAny(_ text: String, _ tokens: [String]) -> Bool {
        tokens.contains { text.contains($0) }
    }
}

/// Active acoustic/genre adaptation regime resolved from `MusicHapticsGenreHint`
/// and live HPSS percussive/harmonic balance.
public enum MusicHapticsGenreProfile: String, Codable, Sendable, CaseIterable {
    case rhythmicPopElectronic
    case rockHipHop
    case classicalAcoustic
    case balladAmbient

    public var swellAffinity: Float {
        switch self {
        case .rhythmicPopElectronic: 0.40
        case .rockHipHop: 0.34
        case .classicalAcoustic: 1.15
        case .balladAmbient: 0.72
        }
    }

    public var beatGapStrength: Float {
        switch self {
        case .rhythmicPopElectronic: 1.00
        case .rockHipHop: 0.96
        case .classicalAcoustic: 0.42
        case .balladAmbient: 0.65
        }
    }

    public var hiHatActivityScale: Float {
        switch self {
        case .rhythmicPopElectronic: 0.88
        case .rockHipHop: 1.00
        case .classicalAcoustic: 0.25
        case .balladAmbient: 0.00
        }
    }

    public var spacingMultiplier: Double {
        switch self {
        case .rhythmicPopElectronic: 1.00
        case .rockHipHop: 0.94
        case .classicalAcoustic: 1.32
        case .balladAmbient: 1.58
        }
    }

    public var transientBodyMultiplier: Float {
        switch self {
        case .rhythmicPopElectronic: 1.00
        case .rockHipHop: 1.12
        case .classicalAcoustic: 0.75
        case .balladAmbient: 0.55
        }
    }
}

public struct MusicHapticsConfiguration: Equatable, Sendable {
    public static let defaultIntensity: Double = 0.75
    public static let intensityRange: ClosedRange<Double> = 0.0...1.0

    public var isEnabled: Bool
    public var intensity: Double
    public var style: MusicHapticsStyle
    public var customProfile: MusicHapticsCustomProfile
    /// What is known about the song these settings are used for.
    public var track: MusicHapticsTrackInfo

    public init(
        isEnabled: Bool = false,
        intensity: Double = MusicHapticsConfiguration.defaultIntensity,
        style: MusicHapticsStyle = .balanced,
        customProfile: MusicHapticsCustomProfile = .default,
        genreHint: MusicHapticsGenreHint = .unknown
    ) {
        self.isEnabled = isEnabled
        self.intensity = Self.clampedIntensity(intensity)
        self.style = style
        self.customProfile = customProfile.sanitized
        self.track = MusicHapticsTrackInfo(genreHint: genreHint)
    }

    public var resolvedParameters: MusicHapticsStyleParameters {
        style == .custom ? customProfile.makeParameters() : style.parameters
    }

    public var genreHint: MusicHapticsGenreHint { track.genreHint }

    public static func clampedIntensity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultIntensity }
        return min(intensityRange.upperBound, max(intensityRange.lowerBound, value))
    }

    /// Boosts strong intensity settings above `defaultIntensity` for crisp, punchy hits
    /// without waking quiet passages where restraint presence is zero.
    public static func strongIntensityBoost(for userIntensity: Float) -> Float {
        let base = Float(defaultIntensity)
        guard userIntensity.isFinite, userIntensity > base else { return 1 }
        let headroom = max(0.001, 1 - base)
        return 1 + min(1, (userIntensity - base) / headroom) * 0.45
    }
}

/// What is known about a song without listening to it: its genre, how loud ReplayGain says it is mastered,
/// how far playback turns it up or down, and whether it plays alone.
public struct MusicHapticsTrackInfo: Equatable, Sendable {
    public let genreHint: MusicHapticsGenreHint
    /// Level the song has on average; nil for a song without a ReplayGain tag.
    public let averageLevel: Float?
    /// Gain playback applies to the whole song before Music Haptics hear it. Always above 0.
    public let programVolume: Float
    /// The song before is still fading out underneath this one.
    public let isBlending: Bool

    /// - Parameters:
    ///   - trackGainDB: The song's ReplayGain track gain, whether or not playback applies it.
    ///   - programGainDB: How far playback turns the whole song up or down right now, with ReplayGain
    ///     and the equalizer.
    ///   - isBlending: Whether a crossfade from the song before is under way.
    public init(
        genreHint: MusicHapticsGenreHint = .unknown,
        trackGainDB: Double? = nil,
        programGainDB: Double? = nil,
        isBlending: Bool = false
    ) {
        self.genreHint = genreHint
        self.averageLevel = Self.level(trackGainDB: trackGainDB)
        self.programVolume = Self.volume(gainDB: programGainDB)
        self.isBlending = isBlending
    }

    /// Level the song's loudest hits reach going by its tag, about 6 dB above its average. The tag only
    /// ever lowers what is expected of an unknown song: it can tell that a song is mastered quietly, not
    /// that it goes beyond full scale.
    var loudLevel: Float? {
        averageLevel.map { min(MusicHapticsRestraint.fullScaleLoudLevel, max(0.03, $0 * 2.1)) }
    }

    /// A track gain of 0 dB stands for an average of -18 LUFS. A gain of exactly 0 is taken for a tag nobody
    /// measured.
    private static func level(trackGainDB gain: Double?) -> Float? {
        guard let gain, gain.isFinite, gain != 0, abs(gain) <= 40 else { return nil }
        return Float(pow(10, (-18 - gain) / 20))
    }

    private static func volume(gainDB gain: Double?) -> Float {
        guard let gain, gain.isFinite else { return 1 }
        let bounded: Double = min(12, max(-40, gain))
        return Float(pow(10, bounded / 20))
    }
}

/// Multi-band normalized energy telemetry including HPSS percussive/harmonic decomposition.
public struct MusicHapticsBandEnergies: Equatable, Sendable {
    public let low: Float          // 20–180 Hz
    public let mid: Float          // 180–2000 Hz
    public let high: Float         // 2000–8000 Hz
    public let percussive: Float
    public let harmonic: Float
    public let subKick: Float
    public let punchBody: Float
    public let snareCrisp: Float
    public let harmonicSwell: Float

    public static let zero = MusicHapticsBandEnergies(low: 0, mid: 0, high: 0)

    public init(
        low: Float,
        mid: Float,
        high: Float,
        percussive: Float = 0,
        harmonic: Float = 0,
        subKick: Float = 0,
        punchBody: Float = 0,
        snareCrisp: Float = 0,
        harmonicSwell: Float = 0
    ) {
        self.low = low
        self.mid = mid
        self.high = high
        self.percussive = percussive
        self.harmonic = harmonic
        self.subKick = subKick
        self.punchBody = punchBody
        self.snareCrisp = snareCrisp
        self.harmonicSwell = harmonicSwell
    }
}

/// Layer B rhythmic transient accent with optional short decaying micro-body envelope (`30–80 ms`).
public struct MusicHapticsTransient: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        case kick
        case punch
        case snare
        case bassAttack
        case hiHat
    }

    public let kind: Kind
    public let intensity: Float
    public let sharpness: Float
    public let bodyDuration: TimeInterval
    public let bodyIntensity: Float
    public let bodySharpness: Float
    /// Sub-hop timing offset (seconds, <= 0) relative to window end for phase-locked scheduling.
    public let offsetSeconds: TimeInterval

    public init(
        kind: Kind,
        intensity: Float,
        sharpness: Float,
        bodyDuration: TimeInterval = 0,
        bodyIntensity: Float = 0,
        bodySharpness: Float = 0.2,
        offsetSeconds: TimeInterval = 0
    ) {
        self.kind = kind
        self.intensity = min(1, max(0, intensity))
        self.sharpness = min(1, max(0, sharpness))
        self.bodyDuration = bodyDuration.isFinite ? min(0.10, max(0, bodyDuration)) : 0
        self.bodyIntensity = min(1, max(0, bodyIntensity))
        self.bodySharpness = min(1, max(0, bodySharpness))
        self.offsetSeconds = offsetSeconds.isFinite ? min(0, max(-0.04, offsetSeconds)) : 0
    }
}

/// Optional causal neural guidance emitted by the bundled `PrimuseMusicHaptics` Core ML model.
public struct MusicHapticsNeuralGuidance: Equatable, Sendable {
    public let kickAccent: Float
    public let snareCrisp: Float
    public let groovePulse: Float
    public let harmonicSwell: Float
    public let rhythmicPopWeight: Float
    public let rockHipHopWeight: Float
    public let classicalAcousticWeight: Float
    public let balladAmbientWeight: Float
    public let confidence: Float

    public init(
        kickAccent: Float,
        snareCrisp: Float,
        groovePulse: Float,
        harmonicSwell: Float,
        rhythmicPopWeight: Float = 0.25,
        rockHipHopWeight: Float = 0.25,
        classicalAcousticWeight: Float = 0.25,
        balladAmbientWeight: Float = 0.25,
        confidence: Float = 1.0
    ) {
        self.kickAccent = min(1, max(0, kickAccent))
        self.snareCrisp = min(1, max(0, snareCrisp))
        self.groovePulse = min(1, max(0, groovePulse))
        self.harmonicSwell = min(1, max(0, harmonicSwell))
        self.rhythmicPopWeight = min(1, max(0, rhythmicPopWeight))
        self.rockHipHopWeight = min(1, max(0, rockHipHopWeight))
        self.classicalAcousticWeight = min(1, max(0, classicalAcousticWeight))
        self.balladAmbientWeight = min(1, max(0, balladAmbientWeight))
        self.confidence = min(1, max(0, confidence))
    }

    public var dominantGenreProfile: MusicHapticsGenreProfile {
        let candidates: [(MusicHapticsGenreProfile, Float)] = [
            (.rhythmicPopElectronic, rhythmicPopWeight),
            (.rockHipHop, rockHipHopWeight),
            (.classicalAcoustic, classicalAcousticWeight),
            (.balladAmbient, balladAmbientWeight),
        ]
        return candidates.max(by: { $0.1 < $1.1 })?.0 ?? .rhythmicPopElectronic
    }
}

/// Output of one real-time analysis hop (~10–20 ms): Layer A controlled harmonic swell +
/// Layer B HPSS rhythmic transients with decaying micro-body envelopes + beat/genre telemetry.
public struct MusicHapticsFrame: Equatable, Sendable {
    public let continuousIntensity: Float
    public let continuousSharpness: Float
    public let transients: [MusicHapticsTransient]
    public let bandEnergies: MusicHapticsBandEnergies
    public let beatConfidence: Float
    public let estimatedBPM: Double?
    public let isSilent: Bool
    public let detectedGenreProfile: MusicHapticsGenreProfile
    public let harmonicSwell: Float
    public let percussiveRatio: Float
    public let neuralGuidanceActive: Bool

    public static let silent = MusicHapticsFrame(
        continuousIntensity: 0,
        continuousSharpness: 0.15,
        transients: [],
        bandEnergies: .zero,
        beatConfidence: 0,
        estimatedBPM: nil,
        isSilent: true
    )

    public init(
        continuousIntensity: Float,
        continuousSharpness: Float,
        transients: [MusicHapticsTransient],
        bandEnergies: MusicHapticsBandEnergies,
        beatConfidence: Float,
        estimatedBPM: Double?,
        isSilent: Bool,
        detectedGenreProfile: MusicHapticsGenreProfile = .rhythmicPopElectronic,
        harmonicSwell: Float = 0,
        percussiveRatio: Float = 0,
        neuralGuidanceActive: Bool = false
    ) {
        self.continuousIntensity = min(1, max(0, continuousIntensity))
        self.continuousSharpness = min(1, max(0, continuousSharpness))
        self.transients = transients
        self.bandEnergies = bandEnergies
        self.beatConfidence = min(1, max(0, beatConfidence))
        self.estimatedBPM = estimatedBPM
        self.isSilent = isSilent
        self.detectedGenreProfile = detectedGenreProfile
        self.harmonicSwell = min(1, max(0, harmonicSwell))
        self.percussiveRatio = min(1, max(0, percussiveRatio))
        self.neuralGuidanceActive = neuralGuidanceActive
    }
}

/// Remembers when the music was last felt. The Settings preview stays out of its way, and plays when the
/// music holds still.
public struct MusicHapticsRecentFeel: Sendable {
    /// Continuous layer below this is not played.
    public static let faintestTexture: Float = 0.015
    private static let fadesAfter: TimeInterval = 2
    private var lastFelt: TimeInterval?

    public init() {}

    /// The haptics of `frame` play at `hostSeconds`.
    public mutating func note(_ frame: MusicHapticsFrame, at hostSeconds: TimeInterval) {
        guard !frame.transients.isEmpty || frame.continuousIntensity >= Self.faintestTexture else { return }
        lastFelt = max(lastFelt ?? hostSeconds, hostSeconds)
    }

    public func isFelt(at hostSeconds: TimeInterval) -> Bool {
        guard let lastFelt else { return false }
        return hostSeconds - lastFelt < Self.fadesAfter
    }
}

// MARK: - Tap batches and hop scheduling

/// Walks Music Haptics through every 10 ms analysis hop of the audio an `AVAudioNode` tap hands
/// over, and decides when each hop's haptics play.
///
/// A tap delivers audio in batches. Apple honours tap buffer sizes only within 100–400 ms, so the
/// 512 frames the pipeline asks for still arrive as one batch of about 100 ms (4,800 frames at
/// 48 kHz) every 100 ms. When a batch arrives, its oldest hop was rendered about 100 ms earlier,
/// longer than the built-in speaker takes to play it.
///
/// Every hop of a batch is analyzed, and all hops of one wake-up share a single offset from render
/// time to haptic time, so the haptics keep the music's 10 ms spacing:
///
///     haptic time = render time + max(output delay, tap lag + margins) - actuation lead
///
/// The trade-off: on slow outputs (Bluetooth, about 150–300 ms) the output delay wins and the
/// haptics land with the sound. On the speaker and wired headphones the tap lag wins, and every
/// haptic is felt about one batch after its sound (roughly 80–100 ms) at a steady delay; the
/// original 20 ms pipeline of builds 139–142 ran about one batch late as well. Firing the late
/// hops right away instead would pile a batch's taps onto one instant and lose the rhythm, and
/// skipping them (with 100 ms batches, builds 143 and later analyzed only the newest 2 of every
/// 10 hops) misses onsets. Every beat felt evenly and a little late is better than a few on time.
///
/// The offset rises at once, by up to `Timing.maximumRaise` per wake-up, when a batch arrives later
/// than the ones before, and eases back by `Timing.relaxationPerHop` per analyzed hop, at most half
/// a hop per wake-up, so a later hop's haptics never overtake an earlier one's. Hops that still
/// cannot be scheduled in time are analyzed for continuity but get no haptics.
///
/// Only a real stall, more than `Timing.maximumBacklog` of audio waiting, drops audio unanalyzed;
/// the newest `Timing.resumeAfterStall` of it is kept.
///
/// Times are host-clock seconds. Frame numbers count from the last restart of the sample ring.
public struct MusicHapticsHopScheduler: Sendable {
    public struct Timing: Equatable, Sendable {
        /// Taptic Engine rise time plus Core Haptics IPC: haptics are commanded this much early.
        public var actuationLead: TimeInterval
        /// The first hop of a wake-up is commanded at least this long after planning, which covers
        /// its analysis and the hand-off to the haptics queue. A tap the analyzer places earlier
        /// inside that hop than the margin allows plays as soon as the driver gets it, a few ms late.
        public var schedulingMargin: TimeInterval
        /// Longest render-to-haptic offset, and the furthest ahead of planning any haptic is
        /// commanded. The Core Haptics driver plays anything 0.65 s or more ahead right away.
        public var maximumOffset: TimeInterval
        /// Most the offset rises from one wake-up to the next.
        public var maximumRaise: TimeInterval
        /// How much the offset eases back per analyzed hop once batches arrive sooner again.
        public var relaxationPerHop: TimeInterval
        /// More audio than this waiting for analysis is a stall.
        public var maximumBacklog: TimeInterval
        /// The newest audio kept when a stall is cut, about one tap batch.
        public var resumeAfterStall: TimeInterval

        public init(
            actuationLead: TimeInterval,
            schedulingMargin: TimeInterval,
            maximumOffset: TimeInterval,
            maximumRaise: TimeInterval,
            relaxationPerHop: TimeInterval,
            maximumBacklog: TimeInterval,
            resumeAfterStall: TimeInterval
        ) {
            self.actuationLead = actuationLead
            self.schedulingMargin = schedulingMargin
            self.maximumOffset = maximumOffset
            self.maximumRaise = maximumRaise
            self.relaxationPerHop = relaxationPerHop
            self.maximumBacklog = maximumBacklog
            self.resumeAfterStall = resumeAfterStall
        }

        public static let standard = Timing(
            actuationLead: 0.009,
            schedulingMargin: 0.012,
            maximumOffset: 0.6,
            maximumRaise: 0.03,
            relaxationPerHop: 0.0005,
            maximumBacklog: 0.5,
            resumeAfterStall: 0.1
        )
    }

    /// The hops one wake-up analyzes, oldest first, and when their haptics play.
    public struct Plan: Equatable, Sendable {
        /// Frame where the first hop's analysis window ends.
        public let firstHopEnd: Int64
        public let hopFrames: Int64
        /// Hops to analyze.
        public let hopCount: Int
        /// Leading hops analyzed only to keep the analysis continuous: too late for haptics.
        public let lateHopCount: Int
        /// Hops a stall dropped unanalyzed before `firstHopEnd`.
        public let droppedHopCount: Int
        /// How long before planning the first hop's audio was rendered.
        public let lag: TimeInterval
        /// Render-to-haptic offset shared by every hop of the plan, before the actuation lead.
        public let offset: TimeInterval
        /// Audio time from the previously analyzed hop to the first hop; longer after a stall.
        public let firstHopDelta: TimeInterval
        let endFrame: Int64
        let endHostSeconds: TimeInterval
        let sampleRate: Double
        let actuationLead: TimeInterval

        public var hopSeconds: TimeInterval { Double(hopFrames) / sampleRate }

        public func hopEnd(at index: Int) -> Int64 {
            firstHopEnd + Int64(index) * hopFrames
        }

        /// When the last frame of the hop's window was rendered.
        public func renderHostSeconds(at index: Int) -> TimeInterval {
            endHostSeconds - Double(endFrame - hopEnd(at: index)) / sampleRate
        }

        /// When the hop's haptics are commanded; nil for a late hop.
        public func hapticHostSeconds(at index: Int) -> TimeInterval? {
            guard index >= lateHopCount else { return nil }
            return renderHostSeconds(at: index) + offset - actuationLead
        }

        /// Audio time the analyzer advances for the hop.
        public func deltaSeconds(at index: Int) -> TimeInterval {
            index == 0 ? firstHopDelta : hopSeconds
        }
    }

    /// Longest batch a tap delivers (Apple's documented upper bound).
    public static let longestTapBatch: TimeInterval = 0.4
    /// A render timestamp further than this from its batch's arrival is not on the host clock
    /// (real ones sit within tens of milliseconds). Kept below `Timing.maximumOffset` minus one
    /// batch, so a skewed clock can never leave every hop too late to schedule.
    public static let renderClockSkewLimit: TimeInterval = 0.5

    public let sampleRate: Double
    public let hopFrames: Int64
    public let timing: Timing
    /// Most audio analyzed after one wake-up; more is a stall.
    public let maximumBacklogFrames: Int64
    /// Hops kept when a stall is cut.
    public let resumeHopCount: Int64
    private var lastHopEnd: Int64?
    private var hasAnalyzedHop = false
    private var currentOffset: TimeInterval?

    /// - Parameters:
    ///   - ringCapacityFrames: Size of the sample ring the hops are read from. A stall is cut
    ///     before the ring could overwrite the oldest waiting window while the longest batch lands.
    ///   - windowFrames: Analysis window (FFT) length; each hop reads this many frames back.
    public init(
        sampleRate: Double,
        ringCapacityFrames: Int,
        windowFrames: Int,
        hopSeconds: TimeInterval = MusicHapticsMelSpec.hopSeconds,
        timing: Timing = .standard
    ) {
        let rate = sampleRate.isFinite && sampleRate > 0 ? min(sampleRate, 10_000_000) : 48_000
        let nominalHop = hopSeconds.isFinite && hopSeconds > 0 ? min(hopSeconds, 1) : 0.01
        let hop = Int64(max(128, Int((rate * nominalHop).rounded())))
        let ringSafe = Int64(max(0, ringCapacityFrames)) - Int64(max(0, windowFrames))
            - Int64((rate * Self.longestTapBatch).rounded(.up))
        let backlogSeconds = timing.maximumBacklog.isFinite ? max(0, min(timing.maximumBacklog, 60)) : 0.5
        let backlog = max(hop, min(Int64((rate * backlogSeconds).rounded()), ringSafe))
        let resumeSeconds = timing.resumeAfterStall.isFinite ? max(0, min(timing.resumeAfterStall, 60)) : 0.1
        let resume = Int64((rate * resumeSeconds / Double(hop)).rounded())
        self.sampleRate = rate
        self.hopFrames = hop
        self.timing = timing
        maximumBacklogFrames = backlog
        resumeHopCount = min(max(1, resume), max(1, backlog / hop))
    }

    /// Power-of-two sample ring size for this rate: a second of audio, which holds the stall
    /// backlog, the longest tap batch and an analysis window. 2^16 frames up to 48 kHz.
    public static func ringCapacityExponent(forSampleRate sampleRate: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 1 else { return 16 }
        return min(20, max(16, Int(log2(sampleRate).rounded(.up))))
    }

    /// Forgets the position and the offset: the next plan starts at the ring's first frame.
    /// Call on seeks, track changes and route changes.
    public mutating func reset() {
        lastHopEnd = nil
        hasAnalyzedHop = false
        currentOffset = nil
    }

    /// Plans the whole hops that arrived since the previous plan. Assumes the caller analyzes
    /// every hop of the returned plan; nil while less than one hop is waiting.
    ///
    /// - Parameters:
    ///   - written: Frames written to the ring since it last restarted.
    ///   - endHostSeconds: When the newest of them was rendered.
    ///   - arrivalHostSeconds: When the newest batch reached the tap, to catch render timestamps
    ///     that are not on the host clock.
    ///   - nowHostSeconds: The moment of planning.
    ///   - outputDelay: Buffering and hardware latency from the tap to the listener's ears.
    public mutating func plan(
        written: Int64,
        endHostSeconds: TimeInterval,
        arrivalHostSeconds: TimeInterval? = nil,
        nowHostSeconds now: TimeInterval,
        outputDelay: TimeInterval
    ) -> Plan? {
        guard written > 0, now.isFinite else { return nil }
        if let lastHopEnd, written < lastHopEnd {
            // The ring restarted (seek, track change) before a reset reached the caller.
            reset()
        }
        let previousEnd = lastHopEnd ?? 0
        let waiting = (written - previousEnd) / hopFrames
        guard waiting > 0 else { return nil }

        let dropped = written - previousEnd > maximumBacklogFrames ? max(0, waiting - resumeHopCount) : 0
        let count = waiting - dropped
        let firstHopEnd = previousEnd + (dropped + 1) * hopFrames
        let lastEnd = firstHopEnd + (count - 1) * hopFrames
        let anchor = Self.renderAnchor(
            endHostSeconds: endHostSeconds,
            arrivalHostSeconds: arrivalHostSeconds,
            nowHostSeconds: now
        )
        let hopSeconds = Double(hopFrames) / sampleRate
        let firstRender = anchor - Double(written - firstHopEnd) / sampleRate
        let lastRender = anchor - Double(written - lastEnd) / sampleRate
        let lag = now - firstRender

        // Offset that commands the first hop `schedulingMargin` after now.
        let required = lag + timing.actuationLead + timing.schedulingMargin
        let outputFloor = outputDelay.isFinite ? max(0, outputDelay) : 0
        var offset = min(max(outputFloor, required), timing.maximumOffset)
        if let previous = currentOffset {
            let relaxation = min(timing.relaxationPerHop * Double(count), hopSeconds / 2)
            offset = min(max(offset, previous - relaxation), previous + timing.maximumRaise)
        }
        // Keep the newest hop inside the driver's scheduling window as well.
        let newestAhead = lastRender + offset - timing.actuationLead - now
        if newestAhead > timing.maximumOffset {
            offset -= newestAhead - timing.maximumOffset
        }
        // Hop k is commanded k hops after the first, so the first ceil(deficit / hop) come too late.
        let deficit = required - offset
        let late = deficit > 0 ? Int64(min(Double(count), (deficit / hopSeconds).rounded(.up))) : 0

        let firstHopDelta = hasAnalyzedHop ? Double(firstHopEnd - previousEnd) / sampleRate : hopSeconds
        lastHopEnd = lastEnd
        hasAnalyzedHop = true
        currentOffset = offset
        return Plan(
            firstHopEnd: firstHopEnd,
            hopFrames: hopFrames,
            hopCount: Int(count),
            lateHopCount: Int(late),
            droppedHopCount: Int(dropped),
            lag: lag,
            offset: offset,
            firstHopDelta: firstHopDelta,
            endFrame: written,
            endHostSeconds: anchor,
            sampleRate: sampleRate,
            actuationLead: timing.actuationLead
        )
    }

    /// When the newest frame was rendered. A timestamp far from its batch's arrival is not on the
    /// host clock, so the batch is taken to have been rendered just before it arrived.
    static func renderAnchor(
        endHostSeconds: TimeInterval,
        arrivalHostSeconds: TimeInterval?,
        nowHostSeconds: TimeInterval
    ) -> TimeInterval {
        let validEnd: TimeInterval? = endHostSeconds.isFinite && endHostSeconds > 0 ? endHostSeconds : nil
        guard let arrival = arrivalHostSeconds, arrival.isFinite, arrival > 0 else {
            return validEnd ?? nowHostSeconds
        }
        guard let end = validEnd, abs(arrival - end) <= renderClockSkewLimit else { return arrival }
        return end
    }
}

/// How the tap actually delivers audio, for one log line per pipeline start: the frames of the
/// first few batches and the time between their arrivals.
public struct MusicHapticsTapCadence: Sendable {
    /// Batches described in the log line.
    public static let batchesToReport = 6

    public private(set) var batchFrames: [Int] = []
    /// Time between consecutive arrivals; a wake-up that found several new batches averages them.
    public private(set) var arrivalIntervals: [TimeInterval] = []
    private var lastBatchNumber: UInt64 = 0
    private var lastArrivalHostSeconds: TimeInterval = 0

    public init() {
        batchFrames.reserveCapacity(Self.batchesToReport)
        arrivalIntervals.reserveCapacity(Self.batchesToReport)
    }

    public var isComplete: Bool { batchFrames.count >= Self.batchesToReport }

    /// Notes the newest batch the ring holds. Returns true when this completes the report.
    /// `batchNumber` counts batches written to the ring, starting at 1.
    @discardableResult
    public mutating func observe(batchNumber: UInt64, frames: Int, arrivalHostSeconds: TimeInterval) -> Bool {
        guard !isComplete, frames > 0, arrivalHostSeconds.isFinite, batchNumber > lastBatchNumber else {
            return false
        }
        if lastBatchNumber > 0 {
            let batches = Double(batchNumber - lastBatchNumber)
            arrivalIntervals.append((arrivalHostSeconds - lastArrivalHostSeconds) / batches)
        }
        batchFrames.append(frames)
        lastBatchNumber = batchNumber
        lastArrivalHostSeconds = arrivalHostSeconds
        return isComplete
    }

    /// The log line: requested and delivered batch sizes, arrival intervals, and how the first
    /// plan after them lines haptics up with the audio.
    public func summary(
        sampleRate: Double,
        requestedFrames: Int,
        plan: MusicHapticsHopScheduler.Plan,
        outputDelay: TimeInterval
    ) -> String {
        let frames = batchFrames.map { String($0) }.joined(separator: "/")
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 0
        let batchSeconds = rate > 0 ? Double(batchFrames.last ?? 0) / rate : 0
        let intervals = arrivalIntervals.map { Self.milliseconds($0) }.joined(separator: "/")
        var line = "MusicHaptics tap: requested \(requestedFrames) frames, got \(frames)"
        line += " at \(Int(rate)) Hz (\(Self.milliseconds(batchSeconds)) ms), arrivals \(intervals) ms apart;"
        line += " first hop rendered \(Self.milliseconds(plan.lag)) ms before analysis,"
        line += " output delay \(Self.milliseconds(outputDelay)) ms,"
        line += " haptics \(Self.milliseconds(plan.offset)) ms after render,"
        line += " \(plan.hopCount) hops this wake-up, \(plan.lateHopCount) late"
        return line
    }

    private static func milliseconds(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds * 1000)
    }
}
