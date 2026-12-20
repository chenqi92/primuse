import Foundation

/// User-selectable tactile profiles shaping rhythmic transient clarity, micro-body weight,
/// beat-gap silence gating, and controlled harmonic swells (#469).
///
/// `classic` is opt-in and brings back the original onset and bass mapping
/// (`MusicHapticsClassicAnalyzer`): an always-on texture plus plain taps, without neural guidance.
public enum MusicHapticsStyle: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case balanced
    case bassFocus
    case rhythmFocus
    case subtle
    case immersive
    case classic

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
                attackTimeSeconds: 0.028,
                releaseTimeSeconds: 0.115
            )
        case .classic:
            // The original default profile. Classic has no beat-gap gate, decaying bodies or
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
                attackTimeSeconds: 0.042,
                releaseTimeSeconds: 0.175
            )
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
    public var genreHint: MusicHapticsGenreHint

    public init(
        isEnabled: Bool = false,
        intensity: Double = MusicHapticsConfiguration.defaultIntensity,
        style: MusicHapticsStyle = .balanced,
        genreHint: MusicHapticsGenreHint = .unknown
    ) {
        self.isEnabled = isEnabled
        self.intensity = Self.clampedIntensity(intensity)
        self.style = style
        self.genreHint = genreHint
    }

    public static func clampedIntensity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultIntensity }
        return min(intensityRange.upperBound, max(intensityRange.lowerBound, value))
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
