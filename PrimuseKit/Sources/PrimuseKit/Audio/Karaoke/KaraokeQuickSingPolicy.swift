import Foundation

/// Quick vocal presets for the Liquid Glass Sing-Along control card.
public enum KaraokeSingAlongPreset: String, CaseIterable, Equatable, Sendable, Identifiable {
    /// Pure accompaniment (`vocal = 0%`, `backing = 100%`).
    case instrumental
    /// Faint guide vocal (`vocal = 15%`, `backing = 100%`).
    case guide
    /// Full original vocal (`vocal = 100%`, `backing = 100%`).
    case original

    public var id: String { rawValue }

    public var mix: KaraokeSingAlongMix {
        switch self {
        case .instrumental:
            KaraokeSingAlongMix(vocal: 0, backing: 1)
        case .guide:
            KaraokeSingAlongMix(vocal: 0.15, backing: 1)
        case .original:
            KaraokeSingAlongMix(vocal: 1, backing: 1)
        }
    }

    /// Matches the active preset within 3% tolerance when `backing` is near unity.
    public static func matching(_ mix: KaraokeSingAlongMix) -> Self? {
        guard mix.backing >= 0.96 else { return nil }
        if mix.vocal <= 0.03 { return .instrumental }
        if abs(mix.vocal - 0.15) <= 0.06 { return .guide }
        if mix.vocal >= 0.97 { return .original }
        return nil
    }
}

/// Rules for Now Playing press-and-hold singing, slide-up locking, and take settlement.
public enum KaraokeQuickSingPolicy {
    /// Hold duration before a press on the Sing-Along control begins microphone capture.
    public static let holdActivationDelay: Duration = .milliseconds(320)
    /// Maximum finger movement (pt) allowed before hold activation so carousel swipes never trigger mic capture.
    public static let maxPreHoldDrift: Double = 18
    /// Upward drag threshold (negative Y translation in points) that locks continuous hands-free singing.
    public static let slideUpLockThreshold: Double = -40
    /// Minimum take duration (seconds) to settle and mix a recording on finger release; shorter releases cancel cleanly.
    public static let minimumTakeDuration: TimeInterval = 1.0
    /// Maximum vocal level kept while actively recording a quick-sing take, so singing over a 100% vocal preset still suppresses the original lead.
    public static let maximumSingingVocalLevel: Double = 0.15

    public static func shouldLock(translationY: Double) -> Bool {
        translationY.isFinite && translationY <= slideUpLockThreshold
    }

    public static func singingMix(from current: KaraokeSingAlongMix) -> KaraokeSingAlongMix {
        KaraokeSingAlongMix(
            vocal: min(current.vocal, maximumSingingVocalLevel),
            backing: max(0.5, current.backing)
        )
    }

    public static func shouldSettleTake(duration: TimeInterval) -> Bool {
        duration.isFinite && duration >= minimumTakeDuration
    }

    public enum AudioControlMode: Equatable, Sendable {
        /// Sing-Along is already enabled by the user: temporarily override its mix and capture vocal.
        case singAlongCapture
        /// Sing-Along is off: apply transient direct spectral vocal reduction without persisting
        /// `singAlongEnabled` or starting an unconfirmed AI model download.
        case directSpectralFallback
        /// Neither Sing-Along nor direct karaoke vocal reduction is available.
        case none
    }

    public static func audioControlMode(
        isSingAlongEnabled: Bool,
        supportsKaraokeVocalReduction: Bool
    ) -> AudioControlMode {
        if isSingAlongEnabled { return .singAlongCapture }
        return supportsKaraokeVocalReduction ? .directSpectralFallback : .none
    }
}

/// Scores a Now Playing quick-sing take: uses line-by-line `KaraokeScorer` when lyric windows
/// were covered, and falls back to frame-level octave-invariant pitch + voice presence when
/// singing an ad-hoc section without timed lyric windows (or between lines).
public struct KaraokeQuickTakeScorer: Sendable {
    public struct Result: Equatable, Sendable {
        public let score: Int
        public let grade: KaraokeGrade
        public let isPitchJudged: Bool
        public let voicedFrames: Int

        public init(score: Int, grade: KaraokeGrade, isPitchJudged: Bool, voicedFrames: Int) {
            self.score = min(100, max(0, score))
            self.grade = grade
            self.isPitchJudged = isPitchJudged
            self.voicedFrames = max(0, voicedFrames)
        }
    }

    private var lineScorer: KaraokeScorer
    private var totalFrames = 0
    private var voicedFrames = 0
    private var pitchedFrames = 0
    private var pitchAccuracySum = 0.0

    public static let minimumVoicedFrames = 5

    public init(lines: [LyricLine] = []) {
        lineScorer = KaraokeScorer(lines: lines, part: .all)
    }

    public mutating func updateLyrics(_ lines: [LyricLine]) {
        lineScorer = KaraokeScorer(lines: lines, part: .all)
    }

    public mutating func record(time: TimeInterval, reference: Double?, sung: Double?) {
        lineScorer.record(time: time, reference: reference, sung: sung)
        totalFrames += 1
        if let sung {
            voicedFrames += 1
            if let reference {
                pitchedFrames += 1
                pitchAccuracySum += KaraokeScorer.pitchAccuracy(sung: sung, reference: reference)
            }
        }
    }

    public mutating func reset() {
        lineScorer.reset()
        totalFrames = 0
        voicedFrames = 0
        pitchedFrames = 0
        pitchAccuracySum = 0
    }

    /// Live or final score once the singer has produced at least `minimumVoicedFrames` (~0.25s).
    public func currentResult() -> Result? {
        guard voicedFrames >= Self.minimumVoicedFrames, totalFrames > 0 else { return nil }
        let lineSummary = lineScorer.summary()
        if !lineSummary.isEmpty {
            let pitchJudged = lineSummary.lines.contains(where: \.isPitchJudged)
            return Result(
                score: lineSummary.totalScore,
                grade: lineSummary.grade,
                isPitchJudged: pitchJudged,
                voicedFrames: voicedFrames
            )
        }
        let presence = min(1.0, Double(voicedFrames) / Double(max(1, totalFrames)) / 0.55)
        if pitchedFrames >= Self.minimumVoicedFrames {
            let meanPitch = pitchAccuracySum / Double(pitchedFrames)
            let raw = Int((100.0 * (0.82 * meanPitch + 0.18 * presence)).rounded())
            let clamped = min(100, max(0, raw))
            return Result(
                score: clamped,
                grade: .grade(for: clamped),
                isPitchJudged: true,
                voicedFrames: voicedFrames
            )
        }
        let fallback = min(96, max(60, Int((60.0 + 35.0 * presence).rounded())))
        return Result(
            score: fallback,
            grade: .grade(for: fallback),
            isPitchJudged: false,
            voicedFrames: voicedFrames
        )
    }
}
