import Foundation

/// Speed-aware timing projections shared by WidgetKit timelines and progress views.
public enum WidgetPlaybackTimingPolicy {
    public static let rateAdjustmentEpsilon: Double = 0.005

    public static func normalizedRate(_ rate: Double?) -> Double {
        guard let rate, rate.isFinite, rate > 0 else { return 1 }
        return rate
    }

    public static func isRateAdjusted(_ rate: Double?) -> Bool {
        abs(normalizedRate(rate) - 1) >= rateAdjustmentEpsilon
    }

    /// The speed as a short label, such as `1.5×`. System timer text advances one second per
    /// second at any speed, so a widget shows this instead of a position it cannot keep right.
    public static func rateLabel(_ rate: Double?, locale: Locale = .current) -> String {
        normalizedRate(rate).formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + "×"
    }

    /// Resolves the effective clock rate for widget snapshots and lyrics timelines.
    /// Live radio, Apple Music, casting, and non-podcast system audio players run at 1.0×;
    /// local PCM and native podcast `AVPlayer` streams honor `requestedPlaybackRate`.
    public static func resolvedClockRate(
        requestedPlaybackRate: Double,
        isLiveRadio: Bool,
        isAppleMusicMode: Bool,
        isCastingMode: Bool,
        isSystemAudioPlaybackActive: Bool,
        systemAudioUsesNativePodcastStream: Bool
    ) -> Double {
        guard !isLiveRadio,
              !isAppleMusicMode,
              !isCastingMode,
              (!isSystemAudioPlaybackActive || systemAudioUsesNativePodcastStream) else {
            return 1
        }
        return normalizedRate(requestedPlaybackRate)
    }

    /// Wall-clock interval over which a `ProgressView(timerInterval:)` or
    /// `Text(timerInterval:)` advances from `0%` to `100%` at `playbackRate`.
    public static func timerRange(
        isPlaying: Bool,
        isLiveStream: Bool,
        elapsed: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double?,
        referenceDate: Date
    ) -> ClosedRange<Date>? {
        guard isPlaying,
              !isLiveStream,
              duration.isFinite,
              duration > 0,
              elapsed.isFinite else { return nil }
        let safeElapsed = max(0, elapsed)
        guard safeElapsed < duration else { return nil }
        let rate = normalizedRate(playbackRate)
        let start = referenceDate.addingTimeInterval(-safeElapsed / rate)
        let end = referenceDate.addingTimeInterval((duration - safeElapsed) / rate)
        guard start.timeIntervalSinceReferenceDate.isFinite,
              end.timeIntervalSinceReferenceDate.isFinite,
              start < end, referenceDate < end else { return nil }
        return start...end
    }

    /// Wall-clock date when the current item naturally reaches `duration` (+1s margin),
    /// accounting for `playbackRate`.
    public static func naturalEndReloadDate(
        state: PlaybackState,
        elapsed: TimeInterval,
        referenceDate: Date,
        now: Date
    ) -> Date? {
        guard now.timeIntervalSinceReferenceDate.isFinite,
              let interval = timerRange(
                isPlaying: state.isPlaying, isLiveStream: state.isLiveStream,
                elapsed: elapsed, duration: state.duration, playbackRate: state.playbackRate,
                referenceDate: referenceDate
              ), now < interval.upperBound else { return nil }
        let reload = interval.upperBound.addingTimeInterval(1)
        return reload.timeIntervalSinceReferenceDate.isFinite && reload > interval.upperBound ? reload : nil
    }

    /// Adjusts a media-duration remaining estimate into wall-clock listening time.
    public static func scaledRemaining(_ remaining: TimeInterval?, playbackRate: Double?) -> TimeInterval? {
        guard let remaining, remaining.isFinite, remaining >= 0 else { return nil }
        let result = remaining / normalizedRate(playbackRate)
        return result.isFinite ? result : nil
    }
}
