import Foundation

/// How one side of a blend changes its level over the blend's progress (0...1).
///
/// The classic crossfade is the equal-power pair (`TransitionCurvePair.equalPower`);
/// the adaptive transitions choose a curve per side. A curve only shapes the
/// level; where the blend starts and ends is the plan's business, and the two
/// node volumes are set independently of each other.
public enum TransitionCurve: Equatable, Sendable {
    /// cos(progress · π/2): the outgoing half of the equal-power pair.
    case equalPowerOut
    /// sin(progress · π/2): the incoming half of the equal-power pair.
    case equalPowerIn
    case linearOut
    case linearIn
    /// The outgoing song stays at its own level for the whole blend: it is
    /// already fading by itself, or its last hit must not be touched.
    case hold
    /// The incoming song enters at its own level at once.
    case full
    /// Equal-power out that is finished after the first `fraction` of the blend.
    case equalPowerOutWithin(fraction: Double)
    /// Equal-power in that is finished after the first `fraction` of the blend.
    case equalPowerInWithin(fraction: Double)
    /// The outgoing song keeps its level and fades out only over the last
    /// `fraction` of the blend: it still reaches silence at the end, so a blend
    /// that ends mid-song does not cut it off at full level.
    case equalPowerOutLate(fraction: Double)

    /// The factor applied to the song's own program volume, 0...1.
    public func gain(at progress: Double) -> Double {
        let p = progress.isFinite ? max(0, min(progress, 1)) : 1
        switch self {
        case .equalPowerOut: return cos(p * .pi / 2)
        case .equalPowerIn: return sin(p * .pi / 2)
        case .linearOut: return 1 - p
        case .linearIn: return p
        case .hold, .full: return 1
        case .equalPowerOutWithin(let fraction):
            return cos(Self.compressed(p, into: fraction) * .pi / 2)
        case .equalPowerInWithin(let fraction):
            return sin(Self.compressed(p, into: fraction) * .pi / 2)
        case .equalPowerOutLate(let fraction):
            // 前段保持原音量,最后 `fraction` 那段按等功率收到 0(离结尾的那一截压进 `fraction`)。
            return sin(Self.compressed(1 - p, into: fraction) * .pi / 2)
        }
    }

    private static func compressed(_ progress: Double, into fraction: Double) -> Double {
        guard fraction.isFinite, fraction > 0 else { return 1 }
        return min(progress / min(fraction, 1), 1)
    }
}

/// The two curves of one blend.
public struct TransitionCurvePair: Equatable, Sendable {
    public var outgoing: TransitionCurve
    public var incoming: TransitionCurve

    public init(outgoing: TransitionCurve, incoming: TransitionCurve) {
        self.outgoing = outgoing
        self.incoming = incoming
    }

    /// What every crossfade used before adaptive transitions existed.
    public static let equalPower = TransitionCurvePair(outgoing: .equalPowerOut, incoming: .equalPowerIn)

    /// Each side scaled by its own program volume (ReplayGain), so a blend
    /// never steps through unity gain. For `equalPower` this is exactly
    /// `ReplayGainPolicy.crossfadeVolumes`.
    public func volumes(
        progress: Double,
        outgoingGain: Float,
        incomingGain: Float
    ) -> ReplayGainPolicy.CrossfadeVolumes {
        ReplayGainPolicy.CrossfadeVolumes(
            outgoing: outgoingGain * Float(outgoing.gain(at: progress)),
            incoming: incomingGain * Float(incoming.gain(at: progress))
        )
    }
}

/// How often the player moves the two volumes during a blend.
public enum TransitionRampTiming {
    /// The ramp every crossfade used before adaptive transitions existed.
    public static let classicTick: TimeInterval = 0.05
    /// Blends shorter than a second step in 10 ms: at 50 ms a 0.3 s blend
    /// would have six steps and the level changes would be audible.
    public static let shortBlendTick: TimeInterval = 0.01

    public static func tick(forAdaptiveDuration duration: TimeInterval) -> TimeInterval {
        duration < 1 ? shortBlendTick : classicTick
    }
}
