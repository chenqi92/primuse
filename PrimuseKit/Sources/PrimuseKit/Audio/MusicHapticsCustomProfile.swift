import Foundation

/// User-tunable Music Haptics profile when `MusicHapticsStyle.custom` is active (#626).
public struct MusicHapticsCustomProfile: Codable, Equatable, Hashable, Sendable {
    public static let `default` = MusicHapticsCustomProfile()

    /// Relative emphasis on low frequencies (kick & sub-bass, `0...1`).
    public var bassFocus: Double
    /// Relative emphasis on mid frequencies (snare & punch, `0...1`).
    public var midFocus: Double
    /// Relative emphasis on high frequencies (hi-hat & crisp accents, `0...1`).
    public var highFocus: Double
    /// Hit detection sensitivity (`0...1`: higher triggers more hits with lower hold-back).
    public var sensitivity: Double
    /// Sustained continuous texture and decaying body feel (`0...1`).
    public var sustainedTexture: Double

    public init(
        bassFocus: Double = 0.70,
        midFocus: Double = 0.55,
        highFocus: Double = 0.35,
        sensitivity: Double = 0.55,
        sustainedTexture: Double = 0.40
    ) {
        self.bassFocus = Self.clamp(bassFocus, fallback: 0.70)
        self.midFocus = Self.clamp(midFocus, fallback: 0.55)
        self.highFocus = Self.clamp(highFocus, fallback: 0.35)
        self.sensitivity = Self.clamp(sensitivity, fallback: 0.55)
        self.sustainedTexture = Self.clamp(sustainedTexture, fallback: 0.40)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bassFocus = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .bassFocus) ?? 0.70, fallback: 0.70)
        midFocus = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .midFocus) ?? 0.55, fallback: 0.55)
        highFocus = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .highFocus) ?? 0.35, fallback: 0.35)
        sensitivity = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? 0.55, fallback: 0.55)
        sustainedTexture = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .sustainedTexture) ?? 0.40, fallback: 0.40)
    }

    public var sanitized: MusicHapticsCustomProfile {
        MusicHapticsCustomProfile(
            bassFocus: bassFocus,
            midFocus: midFocus,
            highFocus: highFocus,
            sensitivity: sensitivity,
            sustainedTexture: sustainedTexture
        )
    }

    public func makeParameters() -> MusicHapticsStyleParameters {
        let bass = Float(Self.clamp(bassFocus, fallback: 0.70))
        let mid = Float(Self.clamp(midFocus, fallback: 0.55))
        let high = Float(Self.clamp(highFocus, fallback: 0.35))
        let sens = Float(Self.clamp(sensitivity, fallback: 0.55))
        let tex = Float(Self.clamp(sustainedTexture, fallback: 0.40))

        let totalBand = max(0.01, bass + mid + high)
        let bassWeight = bass / totalBand
        let midWeight = mid / totalBand
        let highWeight = high / totalBand

        // Higher sensitivity lowers onset thresholds and lightens dense-passage hold-back,
        // while quiet passages remain gated by `MusicHapticsRestraint`.
        let thresholdShift = (0.5 - sens) * 0.42
        let kickThreshold = max(1.05, 1.38 + thresholdShift - (bass - 0.5) * 0.18)
        let punchThreshold = max(1.12, 1.48 + thresholdShift - (mid - 0.5) * 0.16)
        let snareThreshold = max(1.16, 1.52 + thresholdShift - (mid - 0.5) * 0.20)
        let hiHatThreshold = max(1.45, 1.95 + thresholdShift - (high - 0.5) * 0.32)

        return MusicHapticsStyleParameters(
            continuousGain: 0.10 + tex * 0.52,
            continuousBassWeight: bassWeight,
            continuousMidWeight: midWeight,
            continuousHighWeight: highWeight,
            continuousSharpnessBase: 0.08 + highWeight * 0.24,
            continuousSharpnessSpectralScale: 0.22 + high * 0.32,
            beatGapSuppression: 0.96 - tex * 0.34,
            transientBodyScale: 0.30 + (0.45 * bass + 0.55 * tex) * 0.70,
            kickThreshold: kickThreshold,
            punchThreshold: punchThreshold,
            snareThreshold: snareThreshold,
            hiHatThreshold: hiHatThreshold,
            kickGain: 0.45 + bass * 0.55,
            punchGain: 0.35 + (0.45 * bass + 0.55 * mid) * 0.60,
            snareGain: 0.30 + mid * 0.68,
            hiHatGain: 0.12 + high * 0.52,
            bassAttackGain: 0.30 + bass * 0.55,
            transientMinSpacingSeconds: Double(0.072 - sens * 0.028),
            tapHoldBack: max(0.35, 0.95 - sens * 0.48),
            attackTimeSeconds: Double(0.044 - sens * 0.018),
            releaseTimeSeconds: Double(0.070 + tex * 0.070)
        )
    }

    private static func clamp(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(1, max(0, value))
    }
}
